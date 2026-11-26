; -----------------------------------------------------------------------------
; resolver.asm — turn user input (url / video id / search text) into a track.
;
;   i64 res_resolve(rest_client* rest, const char* input, res_result* out)
;     fills out (caller pre-zeroed; strings owned by out, freed by res_free):
;       RES_KIND_VIDEO: key=videoId, title/dur from /player (best effort)
;       RES_KIND_DIRECT: key=input url, title=""
;       RES_KIND_ERROR: out->err = RES_ERR_*
;   void res_free(res_result* out)
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_strlen
extern pg_strdup
extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_log
extern buf_init
extern buf_free
extern buf_reset
extern buf_append_str
extern buf_append_ch
extern arena_create
extern arena_destroy
extern json_parse
extern yt_parse_input
extern yt_search
extern yt_search_first
extern yt_player
extern yt_player_extract

section .rodata
m_mod:    db "resolver", 0
i_video:  db "resolved %s -> video %s (%s)", 0
i_direct: db "resolved direct url %s", 0
i_search_hit: db "search %s -> video %s (%s)", 0
w_search_fail: db "youtube search failed (status %d)", 0
w_no_result: db "no results for %s", 0
w_player_fail: db "youtube player failed for %s (status %d)", 0
e_oom:    db "out of memory in resolver", 0
s_empty:  db "", 0

section .text

; -----------------------------------------------------------------------------
; internal: res_take(buf_t* b rdi) -> char* (owned) or "" — steals data.
; -----------------------------------------------------------------------------
res_take:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    mov     rax, [rbx + buf_t.data]
    test    rax, rax
    jz      .empty
    ; detach
    mov     qword [rbx + buf_t.data], 0
    mov     qword [rbx + buf_t.len], 0
    mov     qword [rbx + buf_t.cap], 0
    mov     qword [rbx + buf_t.own], 0
    jmp     .out
.empty:
    lea     rax, [s_empty]
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 res_resolve(rest rdi, input rsi, out rdx)
; Frame: [rsp+0..31] id buf, [rsp+32..63] title buf, [rsp+64..95] url buf,
;        [rsp+96] rest, [rsp+104] input, [rsp+112] out, [rsp+120] arena,
;        [rsp+128] dur_ms, [rsp+136] rc.
; (K=3, sub 144)
; -----------------------------------------------------------------------------
global res_resolve
res_resolve:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 152
    mov     [rsp + 96], rdi
    mov     [rsp + 104], rsi
    mov     [rsp + 112], rdx
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp + 32]
    call    buf_init
    lea     rdi, [rsp + 64]
    call    buf_init
    ; parse input
    mov     rdi, [rsp + 104]
    lea     rsi, [rsp]
    call    yt_parse_input
    mov     [rsp + 136], rax
    cmp     rax, 2
    je      .direct
    cmp     rax, 1
    je      .have_video
    ; ---- search ----
    mov     rdi, [rsp + 96]
    mov     rsi, [rsp + 104]
    lea     rdx, [rsp + 64]          ; url buf reused as response body
    call    yt_search
    cmp     rax, 200
    jl      .search_fail
    cmp     rax, 300
    jge     .search_fail
    ; parse and pick first result
    call    arena_create
    mov     [rsp + 120], rax
    mov     rdi, rax
    mov     rsi, [rsp + 64 + buf_t.data]
    test    rsi, rsi
    jz      .search_no_result
    mov     rdx, [rsp + 64 + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .search_no_result
    mov     rdi, rax
    lea     rsi, [rsp]
    lea     rdx, [rsp + 32]
    lea     rcx, [rsp + 128]
    call    yt_search_first
    test    eax, eax
    jz      .search_no_result
    mov     rdi, [rsp + 120]
    call    arena_destroy
    ; NUL-terminate id buf
    lea     rdi, [rsp]
    xor     esi, esi
    call    buf_append_ch
    jmp     .have_video
.search_no_result:
    mov     rdi, [rsp + 120]
    call    arena_destroy
    mov     rcx, [rsp + 112]
    mov     qword [rcx + res_result.kind], RES_KIND_ERROR
    mov     qword [rcx + res_result.err], RES_ERR_NO_RESULT
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_no_result]
    mov     rcx, [rsp + 104]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .out_clear
.search_fail:
    mov     rcx, [rsp + 112]
    mov     qword [rcx + res_result.kind], RES_KIND_ERROR
    mov     qword [rcx + res_result.err], RES_ERR_NET
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_search_fail]
    mov     rcx, rax
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .out_clear

.direct:
    ; key = input, title = ""
    mov     rdi, [rsp + 112]
    mov     rsi, [rsp + 104]
    call    pg_strdup
    test    rax, rax
    jz      .oom
    mov     rcx, [rsp + 112]
    mov     [rcx + res_result.key], rax
    mov     rax, RES_KIND_DIRECT
    mov     [rcx + res_result.kind], rax
    lea     rax, [s_empty]
    mov     rcx, [rsp + 112]
    mov     [rcx + res_result.title], rax
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_direct]
    mov     rcx, [rsp + 104]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    xor     r12d, r12d
    jmp     .out

.have_video:
    ; id in [rsp] buf (NUL-terminated), title maybe in [rsp+32]
    lea     rdi, [rsp + 32]
    xor     esi, esi
    call    buf_append_ch
    ; try player for stream url + details (best effort — title may be set)
    lea     rdi, [rsp]
    call    buf_reset
    lea     rdi, [rsp + 64]
    call    buf_reset
    mov     rdi, [rsp + 96]
    lea     rsi, [rsp]
    lea     rdx, [rsp + 64]
    call    yt_player
    cmp     rax, 200
    jl      .player_skip
    cmp     rax, 300
    jge     .player_skip
    call    arena_create
    mov     [rsp + 120], rax
    mov     rdi, rax
    mov     rsi, [rsp + 64 + buf_t.data]
    test    rsi, rsi
    jz      .player_skip_destroy
    mov     rdx, [rsp + 64 + buf_t.len]
    call    json_parse
    test    rax, rax
    jz      .player_skip_destroy
    mov     rdi, rax
    lea     rsi, [rsp + 64]          ; url buf (reset+filled by extract)
    lea     rdx, [rsp + 32]          ; title buf
    lea     rcx, [rsp + 128]
    call    yt_player_extract
    mov     [rsp + 136], rax
    ; NUL-terminate url+title
    lea     rdi, [rsp + 64]
    xor     esi, esi
    call    buf_append_ch
    lea     rdi, [rsp + 32]
    xor     esi, esi
    call    buf_append_ch
    mov     rdi, [rsp + 120]
    call    arena_destroy
    ; botgate?
    cmp     qword [rsp + 136], RES_ERR_BOTGATE
    je      .player_botgate
    jmp     .video_done
.player_skip_destroy:
    mov     rdi, [rsp + 120]
    call    arena_destroy
.player_skip:
    xor     eax, eax
    mov     [rsp + 136], rax
.player_botgate:
.video_done:
    ; fill result: kind=VIDEO (or ERROR on botgate), key=id, title, dur
    mov     rcx, [rsp + 112]
    cmp     qword [rsp + 136], RES_ERR_BOTGATE
    jne     .kind_video
    mov     qword [rcx + res_result.kind], RES_KIND_ERROR
    mov     qword [rcx + res_result.err], RES_ERR_BOTGATE
    jmp     .out_clear
.kind_video:
    mov     qword [rcx + res_result.kind], RES_KIND_VIDEO
    mov     qword [rcx + res_result.err], 0
    mov     rax, [rsp + 128]
    mov     [rcx + res_result.dur_ms], rax
    ; key
    mov     rdi, [rsp]
    call    pg_strdup
    test    rax, rax
    jz      .oom
    mov     rcx, [rsp + 112]
    mov     [rcx + res_result.key], rax
    ; title
    lea     rdi, [rsp + 32]
    call    res_take
    mov     rcx, [rsp + 112]
    mov     [rcx + res_result.title], rax
    ; stream url (optional — key holds videoId; the player url goes nowhere
    ; here; playback resolves it fresh).  Log.
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_video]
    mov     rcx, [rsp + 104]
    mov     r8, [rsp + 112]
    mov     r8, [r8 + res_result.key]
    mov     r9, [rsp + 112]
    mov     r9, [r9 + res_result.title]
    call    pg_log
    xor     r12d, r12d
    jmp     .out

.oom:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_oom]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rcx, [rsp + 112]
    mov     qword [rcx + res_result.kind], RES_KIND_ERROR
    mov     qword [rcx + res_result.err], RES_ERR_NET

.out_clear:
    xor     r12d, r12d
    jmp     .out
.out:
    lea     rdi, [rsp]
    call    buf_free
    lea     rdi, [rsp + 32]
    call    buf_free
    lea     rdi, [rsp + 64]
    call    buf_free
    mov     rax, r12
    add     rsp, 152
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void res_free(res_result* out rdi)
; -----------------------------------------------------------------------------
global res_free
res_free:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, [rbx + res_result.key]
    test    rdi, rdi
    jz      .nk
    call    pg_free
.nk:
    mov     rdi, [rbx + res_result.title]
    test    rdi, rdi
    jz      .nt
    ; title may be the shared empty literal; only free heap-looking ptrs
    ; (empty literal lives in .rodata; simple guard: skip if == s_empty)
    lea     rax, [s_empty]
    cmp     rdi, rax
    je      .nt
    call    pg_free
.nt:
    mov     qword [rbx + res_result.kind], RES_KIND_ERROR
    mov     qword [rbx + res_result.key], 0
    mov     qword [rbx + res_result.title], 0
    mov     qword [rbx + res_result.dur_ms], 0
    mov     qword [rbx + res_result.err], 0
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
