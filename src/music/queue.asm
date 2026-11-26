; -----------------------------------------------------------------------------
; queue.asm — music track queue (singly linked list + loop modes).
;
; The queue holds PENDING tracks only; the player owns the currently playing
; track.  Loop modes are stored here for persistence.
;
;   void  queue_init(queue_t* q)
;   void  queue_destroy(queue_t* q)
;   void  q_push(queue_t* q, track_t* t)          ; takes ownership
;   track_t* q_take_next(queue_t* q)              ; unlinks, caller owns
;   track_t* q_peek(queue_t* q)                   ; borrowed
;   track_t* q_remove_at(queue_t* q, u64 idx1)    ; 1-based; caller owns
;   void  q_shuffle(queue_t* q)                   ; Fisher-Yates (getrandom)
;
;   track_t* track_create(const char* key, const char* title, const char* url,
;                         u64 duration_ms, u64 requester_id,
;                         const char* requester)
;   void  track_destroy(track_t* t)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_strdup
extern pg_log

%define SYS_getrandom    318

section .rodata
m_mod:  db "queue", 0
e_rand: db "getrandom failed, keeping order", 0
e_unknown: db "unknown", 0

section .text

; -----------------------------------------------------------------------------
; void queue_init(q rdi)
; -----------------------------------------------------------------------------
global queue_init
queue_init:
    push    rbp
    mov     rbp, rsp
    mov     qword [rdi + queue_t.head], 0
    mov     qword [rdi + queue_t.tail], 0
    mov     qword [rdi + queue_t.count], 0
    mov     qword [rdi + queue_t.loop], LOOP_OFF
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void queue_destroy(q rdi)      (K=1, sub 8)
; -----------------------------------------------------------------------------
global queue_destroy
queue_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
.loop:
    mov     rdi, rbx
    call    q_take_next
    test    rax, rax
    jz      .done
    mov     rdi, rax
    call    track_destroy
    jmp     .loop
.done:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void q_push(q rdi, track t rsi)
; -----------------------------------------------------------------------------
global q_push
q_push:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    test    r12, r12
    jz      .out
    mov     qword [r12 + track_t.next], 0
    cmp     qword [rbx + queue_t.tail], 0
    jne     .append
    mov     [rbx + queue_t.head], r12
    jmp     .set_tail
.append:
    mov     rax, [rbx + queue_t.tail]
    mov     [rax + track_t.next], r12
.set_tail:
    mov     [rbx + queue_t.tail], r12
    inc     qword [rbx + queue_t.count]
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; track_t* q_take_next(q rdi)
; -----------------------------------------------------------------------------
global q_take_next
q_take_next:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rax, [rbx + queue_t.head]
    test    rax, rax
    jz      .out
    mov     rcx, [rax + track_t.next]
    mov     [rbx + queue_t.head], rcx
    test    rcx, rcx
    jnz     .not_last
    mov     qword [rbx + queue_t.tail], 0
.not_last:
    mov     qword [rax + track_t.next], 0
    dec     qword [rbx + queue_t.count]
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; track_t* q_peek(q rdi)
; -----------------------------------------------------------------------------
global q_peek
q_peek:
    push    rbp
    mov     rbp, rsp
    mov     rax, [rdi + queue_t.head]
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; track_t* q_remove_at(q rdi, idx1 rsi)       (K=2, sub 8)
; -----------------------------------------------------------------------------
global q_remove_at
q_remove_at:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    test    r12, r12
    jz      .none
    mov     rax, [rbx + queue_t.head]
    test    rax, rax
    jz      .none
    cmp     r12, 1
    jne     .not_first
    ; remove head
    mov     rcx, [rax + track_t.next]
    mov     [rbx + queue_t.head], rcx
    test    rcx, rcx
    jnz     .fix_cnt
    mov     qword [rbx + queue_t.tail], 0
    jmp     .fix_cnt
.not_first:
    ; walk: rax = element at 1-based position (idx-1); rdx = position of rax
    mov     rdx, 1
.walk:
    lea     rcx, [rdx + 1]
    cmp     rcx, r12
    jae     .found_prev
    mov     rax, [rax + track_t.next]
    test    rax, rax
    jz      .none
    inc     rdx
    jmp     .walk
.found_prev:
    ; victim = rax->next
    mov     rcx, [rax + track_t.next]
    test    rcx, rcx
    jz      .none
    mov     rdx, [rcx + track_t.next]
    mov     [rax + track_t.next], rdx
    test    rdx, rdx
    jnz     .unlinked
    mov     [rbx + queue_t.tail], rax
.unlinked:
    mov     qword [rcx + track_t.next], 0
    mov     rax, rcx
.fix_cnt:
    dec     qword [rbx + queue_t.count]
    jmp     .out
.none:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void q_shuffle(q rdi)
; Frame: [rsp]  arr, [rsp+8] n, [rsp+16] i, [rsp+24] j, [rsp+32] rnd.
; (K=1, sub 56 — wait: K=1 needs S%16==8; 56%16=8 OK)
; -----------------------------------------------------------------------------
global q_shuffle
q_shuffle:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 56
    mov     rbx, rdi
    mov     rax, [rbx + queue_t.count]
    mov     [rsp + 8], rax          ; n
    cmp     rax, 2
    jb      .done                   ; 0 or 1: nothing to shuffle
    ; arr = malloc(n * 8)
    mov     rdi, rax
    shl     rdi, 3
    call    pg_malloc
    test    rax, rax
    jz      .done
    mov     [rsp], rax
    ; collect pointers (rax walks, rcx index)
    mov     rax, [rbx + queue_t.head]
    xor     rcx, rcx
.collect:
    test    rax, rax
    jz      .collected
    mov     rdx, [rsp]
    mov     [rdx + rcx*8], rax
    mov     rax, [rax + track_t.next]
    inc     rcx
    jmp     .collect
.collected:
    ; Fisher-Yates: i = n-1 downto 1
    mov     rax, [rsp + 8]
    dec     rax
    mov     [rsp + 16], rax
.fy:
    cmp     qword [rsp + 16], 1
    jb      .relink
    lea     rdi, [rsp + 32]
    mov     esi, 8
    xor     edx, edx
    mov     eax, SYS_getrandom
    syscall
    cmp     rax, 8
    jne     .rand_fail
    ; j = rnd % (i+1)
    mov     rax, [rsp + 32]
    mov     rcx, [rsp + 16]
    inc     rcx
    xor     rdx, rdx
    div     rcx
    mov     [rsp + 24], rdx
    ; swap arr[i] and arr[j]
    mov     rax, [rsp]
    mov     rcx, [rsp + 16]
    mov     rdx, [rsp + 24]
    mov     rsi, [rax + rcx*8]
    mov     rdi, [rax + rdx*8]
    mov     [rax + rcx*8], rdi
    mov     [rax + rdx*8], rsi
    dec     qword [rsp + 16]
    jmp     .fy
.rand_fail:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [e_rand]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    ; fall through: relink with whatever order we have
.relink:
    ; q->head = arr[0]
    mov     rax, [rsp]
    mov     rdx, [rax]
    mov     [rbx + queue_t.head], rdx
    ; for k in 0..n-2: arr[k]->next = arr[k+1]
    xor     r8, r8                  ; k
    mov     rcx, [rsp + 8]          ; n
.rloop:
    lea     r9, [r8 + 1]
    cmp     r9, rcx
    jae     .rlast
    mov     rax, [rsp]
    mov     rdx, [rax + r9*8]       ; arr[k+1]
    mov     rax, [rax + r8*8]       ; arr[k]
    mov     [rax + track_t.next], rdx
    mov     r8, r9
    jmp     .rloop
.rlast:
    ; arr[n-1]->next = 0; q->tail = arr[n-1]
    mov     rax, [rsp]
    mov     rcx, [rsp + 8]
    dec     rcx
    mov     rdx, [rax + rcx*8]
    mov     qword [rdx + track_t.next], 0
    mov     [rbx + queue_t.tail], rdx
    mov     rdi, [rsp]
    call    pg_free
.done:
    add     rsp, 56
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; track_t* track_create(key rdi, title rsi, url rdx, duration_ms rcx,
;                       requester_id r8, requester r9)
; Frame: [rsp] key, [rsp+8] title, [rsp+16] url, [rsp+24] dur, [rsp+32] rid,
;        [rsp+40] requester.
; (K=4, sub 48)
; -----------------------------------------------------------------------------
global track_create
track_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 48
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8
    mov     [rsp + 40], r9
    mov     rdi, TRACK_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .out
    mov     rbx, rax
    mov     rdi, [rsp]
    call    pg_strdup
    mov     [rbx + track_t.key], rax
    mov     rdi, [rsp + 8]
    call    pg_strdup
    mov     [rbx + track_t.title], rax
    mov     rdi, [rsp + 16]
    call    pg_strdup
    mov     [rbx + track_t.url], rax
    mov     rax, [rsp + 24]
    mov     [rbx + track_t.duration_ms], rax
    mov     rax, [rsp + 32]
    mov     [rbx + track_t.requester_id], rax
    mov     rdi, [rsp + 40]
    test    rdi, rdi
    jnz     .have_name
    lea     rdi, [e_unknown]
.have_name:
    call    pg_strdup
    mov     [rbx + track_t.requester], rax
    mov     rax, rbx
.out:
    add     rsp, 48
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void track_destroy(t rdi)
; -----------------------------------------------------------------------------
global track_destroy
track_destroy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, [rbx + track_t.key]
    call    pg_free
    mov     rdi, [rbx + track_t.title]
    call    pg_free
    mov     rdi, [rbx + track_t.url]
    call    pg_free
    mov     rdi, [rbx + track_t.requester]
    call    pg_free
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
