; -----------------------------------------------------------------------------
; memory.asm — allocation helpers on top of libc malloc + arena allocator.
;
; pg_malloc/pg_zalloc/pg_realloc/pg_free never return NULL: on out-of-memory
; the process logs and aborts, which is the only sane recovery for a bot.
; Arenas are used for parse trees (JSON) that share a single lifetime.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern malloc
extern calloc
extern realloc
extern free
extern abort

extern pg_log_fatal_oom

section .text

; -----------------------------------------------------------------------------
; void* pg_malloc(u64 n)
; -----------------------------------------------------------------------------
global pg_malloc
pg_malloc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rdi
    sub     rsp, 8
    mov     rax, [rsp + 24]         ; caller return address
    mov     [rel g_alloc_caller], rax
    test    rdi, rdi
    jnz     .nonzero
    mov     edi, 1                  ; malloc(0) may return NULL; force 1
.nonzero:
    call    malloc wrt ..plt
    test    rax, rax
    jz      .oom
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
.oom:
    mov     rdi, rbx
    call    pg_log_fatal_oom        ; logs and aborts
    ud2

; -----------------------------------------------------------------------------
; void* pg_zalloc(u64 n)
; -----------------------------------------------------------------------------
section .data
global g_alloc_caller
g_alloc_caller: dq 0

section .text
global pg_zalloc
pg_zalloc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rdi
    sub     rsp, 8
    mov     rax, [rsp + 24]
    mov     [rel g_alloc_caller], rax
    test    rdi, rdi
    jnz     .nonzero
    mov     edi, 1
.nonzero:
    mov     esi, 1
    call    calloc wrt ..plt
    test    rax, rax
    jz      .oom
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
.oom:
    mov     rdi, rbx
    call    pg_log_fatal_oom
    ud2

; -----------------------------------------------------------------------------
; void* pg_realloc(void* p, u64 n)
; -----------------------------------------------------------------------------
global pg_realloc
pg_realloc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rsi
    sub     rsp, 8
    mov     rax, [rsp + 24]
    mov     [rel g_alloc_caller], rax
    test    rdi, rdi
    jnz     .nonnull
    mov     edi, 1                  ; realloc(NULL, n) == malloc(n); avoid 0
.nonnull:
    test    rsi, rsi
    jnz     .nonzero
    mov     esi, 1
.nonzero:
    call    realloc wrt ..plt
    test    rax, rax
    jz      .oom
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
.oom:
    mov     rdi, rbx
    call    pg_log_fatal_oom
    ud2

; -----------------------------------------------------------------------------
; void pg_free(void* p)  — free(NULL) is legal
; -----------------------------------------------------------------------------
global pg_free
pg_free:
    push    rbp
    mov     rbp, rsp
    test    rdi, rdi
    jz      .null
    call    free wrt ..plt
.null:
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; Arena allocator
; -----------------------------------------------------------------------------

; arena_t* arena_create(void)
global arena_create
arena_create:
    push    rbp
    mov     rbp, rsp
    mov     rdi, arena_t_size
    call    pg_zalloc               ; zeroed arena: no chunks yet
    pop     rbp
    ret

; void arena_destroy(arena_t* a)
global arena_destroy
arena_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, [rdi + arena_t.chunks]
.loop:
    test    rbx, rbx
    jz      .done
    mov     r12, [rbx + arena_chunk_t.next]
    mov     rdi, rbx
    call    pg_free
    mov     rbx, r12
    jmp     .loop
.done:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: allocate a new chunk and make it current.
; rdi = arena, rsi = minimum data size.  Returns rax = data ptr of new chunk.
arena_new_chunk:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi                ; arena
    mov     r12, rsi                ; min data size
    add     r12, ARENA_CHUNK_HDR_SIZE + 15
    and     r12, -16
    cmp     r12, ARENA_DEFAULT_CHUNK
    jae     .use_size
    mov     r12, ARENA_DEFAULT_CHUNK
.use_size:
    mov     rdi, r12
    call    pg_malloc
    mov     rdi, rax
    mov     [rdi + arena_chunk_t.size], r12
    mov     rax, [rbx + arena_t.chunks]
    mov     [rdi + arena_chunk_t.next], rax
    mov     [rbx + arena_t.chunks], rdi
    lea     rax, [rdi + ARENA_CHUNK_HDR_SIZE]
    mov     [rbx + arena_t.cur], rax
    lea     rdx, [rdi + r12]
    mov     [rbx + arena_t.end], rdx
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void* arena_alloc(arena_t* a, u64 n)  — result 16-byte aligned
global arena_alloc
arena_alloc:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi                ; arena
    mov     r12, rsi                ; n
    add     r12, 15
    and     r12, -16                ; rounded request
    mov     rax, [rbx + arena_t.cur]
    test    rax, rax
    jz      .new_chunk
    mov     rdx, rax
    add     rdx, r12
    cmp     rdx, [rbx + arena_t.end]
    ja      .new_chunk
    mov     [rbx + arena_t.cur], rdx
    pop     r12
    pop     rbx
    pop     rbp
    ret
.new_chunk:
    mov     rdi, rbx
    mov     rsi, r12
    call    arena_new_chunk
    mov     rax, [rbx + arena_t.cur]
    mov     rdx, rax
    add     rax, r12
    mov     [rbx + arena_t.cur], rax
    mov     rax, rdx
    pop     r12
    pop     rbx
    pop     rbp
    ret

; char* arena_strdup(arena_t* a, const char* s)
global arena_strdup
arena_strdup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    sub     rsp, 8
    test    r12, r12
    jz      .null
    xor     r13, r13                ; len
.len_loop:
    cmp     byte [r12 + r13], 0
    je      .len_done
    inc     r13
    jmp     .len_loop
.len_done:
    lea     rsi, [r13 + 1]
    mov     rdi, rbx
    call    arena_alloc
    mov     rdi, rax
    mov     rsi, r12
    mov     rdx, r13
    call    memcpy_fast
    mov     byte [rdi + r13], 0
    mov     rax, rdi
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.null:
    mov     rdi, rbx
    mov     esi, 16
    call    arena_alloc
    mov     byte [rax], 0
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; char* arena_memdup(arena_t* a, const void* p, u64 n)
; Copy of n bytes with an extra NUL terminator appended.
global arena_memdup
arena_memdup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    sub     rsp, 8
    mov     r12, rsi
    mov     r13, rdx
    lea     rsi, [r13 + 1]
    mov     rdi, rbx
    call    arena_alloc
    mov     rdi, rax
    mov     rsi, r12
    mov     rdx, r13
    test    rdx, rdx
    jz      .nodata
    call    memcpy_fast
.nodata:
    mov     byte [rdi + r13], 0
    mov     rax, rdi
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void* memcpy_fast(void* dst, const void* src, u64 n)
; Copy helper: qword moves while 8+ bytes remain, then bytes.
global memcpy_fast
memcpy_fast:
    xor     rcx, rcx
.loop:
    cmp     rcx, rdx
    jae     .done
    mov     rax, rdx
    sub     rax, rcx                ; remaining
    cmp     rax, 8
    jb      .byte
    mov     r8, [rsi + rcx]
    mov     [rdi + rcx], r8
    add     rcx, 8
    jmp     .loop
.byte:
    mov     al, [rsi + rcx]
    mov     [rdi + rcx], al
    inc     rcx
    jmp     .loop
.done:
    mov     rax, rdi
    ret
