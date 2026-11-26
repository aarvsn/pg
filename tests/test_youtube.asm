; -----------------------------------------------------------------------------
; test_youtube.asm — URL/input parsing and innertube JSON extraction tests.
; Network part is optional: on failure it prints SKIP and still passes.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern yt_parse_input
extern yt_search_first
extern yt_player_extract
extern buf_init
extern buf_free
extern buf_reset
extern arena_create
extern arena_destroy
extern json_parse
extern json_obj_get
extern json_arr_get
extern json_get_str
extern pg_strlen
extern test_check_str
extern exit

section .rodata
u_watch:  db "https://www.youtube.com/watch?v=dQw4w9WgXcQ", 0
u_short:  db "https://www.youtube.com/shorts/abcdefghijk", 0
u_be:     db "https://youtu.be/kJQP7kiw5Fk?t=30", 0
u_music:  db "https://music.youtube.com/watch?v=abc123XYZ-_", 0
u_embed:  db "https://www.youtube-nocookie.com/embed/xyz789abcde", 0
u_direct: db "https://cdn.example.org/stream.ogg", 0
u_http:   db "http://example.com:8080/file.mp3", 0
q_text:   db "never gonna give you up", 0
id_bare:  db "dQw4w9WgXcQ", 0
id_bad:   db "dQw4w9WgXc", 0            ; 10 chars -> search

exp_id1:  db "dQw4w9WgXcQ", 0
exp_id2:  db "abcdefghijk", 0
exp_id3:  db "kJQP7kiw5Fk", 0
exp_id4:  db "abc123XYZ-_", 0
exp_id5:  db "xyz789abcde", 0

j_search: db `{"contents":[{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"vid11111111","title":{"runs":[{"text":"Song A"}]},"lengthText":{"simpleText":"3:41"}}},{"videoRenderer":{"videoId":"vid22222222","title":{"runs":[{"text":"Song B"}]},"lengthText":{"simpleText":"1:02:03"}}}]}},{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"vid33333333"}}]}}]}`, 0
exp_vid:  db "vid11111111", 0
exp_t1:   db "Song A", 0

j_player: db `{"playabilityStatus":{"status":"OK"},"videoDetails":{"title":"Cool Track","lengthSeconds":"187"},"streamingData":{"adaptiveFormats":[{"mimeType":"video/mp4; codecs=avc1","url":"https://v.example/v"},{"mimeType":"audio/mp4; codecs=mp4a","url":"https://v.example/audio?dur=1"},{"mimeType":"audio/webm; codecs=opus","url":"https://v.example/audio2"}],"formats":[]}}`, 0
exp_url:  db "https://v.example/audio?dur=1", 0
exp_t2:   db "Cool Track", 0

j_gate:   db `{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you're not a bot"}}`, 0

okmsg:  db "test_youtube: all checks passed", 0
skipmsg: db "test_youtube: live network part skipped (offline/bot-gated)", 0
nl:     db 10

section .bss
idbuf:   resq 4
titlebuf: resq 4
urlbuf:  resq 4
arena:   resq 1
dur:     resq 1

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

    lea     rdi, [idbuf]
    call    buf_init
    lea     rdi, [titlebuf]
    call    buf_init
    lea     rdi, [urlbuf]
    call    buf_init

    ; ---- URL forms -> video kind (1) ----
    lea     rdi, [u_watch]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "watch form"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id1, "watch id"

    lea     rdi, [u_short]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "shorts form"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id2, "shorts id"

    lea     rdi, [u_be]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "youtu.be form"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id3, "youtu.be id (t= ignored)"

    lea     rdi, [u_music]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "music form"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id4, "music id"

    lea     rdi, [u_embed]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "embed form"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id5, "embed id"

    ; ---- direct urls -> kind 2 ----
    lea     rdi, [u_direct]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 2, "direct https"
    lea     rdi, [u_http]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 2, "direct http"

    ; ---- bare id / text query ----
    lea     rdi, [id_bare]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 1, "bare id"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_id1, "bare id value"
    lea     rdi, [id_bad]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 0, "10-char id is a search"
    lea     rdi, [q_text]
    lea     rsi, [idbuf]
    call    yt_parse_input
    CHECK_U64 rax, 0, "query is search"

    ; ---- search response extraction ----
    call    arena_create
    mov     [arena], rax
    lea     rdi, [j_search]
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, [arena]
    lea     rsi, [j_search]
    call    json_parse
    test    rax, rax
    jnz     .parsed
    lea     rdi, [m_parse]
    call    test_fail
.parsed:
    mov     rdi, rax
    lea     rsi, [idbuf]
    lea     rdx, [titlebuf]
    lea     rcx, [dur]
    call    yt_search_first
    CHECK_U64 rax, 1, "search hit"
    lea     rax, [idbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_vid, "first videoId"
    lea     rax, [titlebuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_t1, "first title"
    mov     rax, [dur]
    CHECK_U64 rax, 221000, "3:41 = 221000 ms"
    mov     rdi, [arena]
    call    arena_destroy

    ; ---- player extraction ----
    call    arena_create
    mov     [arena], rax
    lea     rdi, [j_player]
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, [arena]
    lea     rsi, [j_player]
    call    json_parse
    ; debug: print element mimeTypes
    mov     r12, rax
    mov     rdi, rax
    lea     rsi, [k_debug_sd]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [k_debug_af]
    call    json_obj_get
    mov     r13, rax
    xor     r14, r14
.dloop:
    mov     rdi, r13
    mov     rsi, r14
    call    json_arr_get
    test    rax, rax
    jz      .ddone
    mov     rdi, rax
    lea     rsi, [k_debug_mt]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .dnull
    mov     rdi, rax
    call    print_str
    jmp     .dnext
.dnull:
    lea     rdi, [m_null]
    call    print_str
.dnext:
    inc     r14
    jmp     .dloop
.ddone:
    mov     rdi, r12
    lea     rsi, [urlbuf]
    lea     rdx, [titlebuf]
    lea     rcx, [dur]
    call    yt_player_extract
    CHECK_U64 rax, 0, "player extract ok"
    lea     rax, [urlbuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_url, "audio/mp4 url picked"
    lea     rax, [titlebuf]
    mov     rax, [rax + buf_t.data]
    CHECK_STR rax, exp_t2, "player title"
    mov     rax, [dur]
    CHECK_U64 rax, 187000, "lengthSeconds 187s"
    mov     rdi, [arena]
    call    arena_destroy

    ; ---- bot-gated player response ----
    call    arena_create
    mov     [arena], rax
    lea     rdi, [j_gate]
    call    pg_strlen
    mov     rdx, rax
    mov     rdi, [arena]
    lea     rsi, [j_gate]
    call    json_parse
    mov     rdi, rax
    lea     rsi, [urlbuf]
    lea     rdx, [titlebuf]
    lea     rcx, [dur]
    call    yt_player_extract
    CHECK_U64 rax, RES_ERR_BOTGATE, "botgate detected"
    mov     rdi, [arena]
    call    arena_destroy

    lea     rdi, [idbuf]
    call    buf_free
    lea     rdi, [titlebuf]
    call    buf_free
    lea     rdi, [urlbuf]
    call    buf_free

    lea     rdi, [okmsg]
    xor     esi, esi
    xor     edx, edx
    call    print_line
    xor     edi, edi
    mov     eax, 231
    syscall


print_str:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    xor     rdx, rdx
.pl:
    cmp     byte [rbx + rdx], 0
    je      .pd
    inc     rdx
    jmp     .pl
.pd:
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 1
    syscall
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 1
    mov     rdx, 1
    syscall
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

print_line:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    xor     rdx, rdx
.pl:
    cmp     byte [rbx + rdx], 0
    je      .pd
    inc     rdx
    jmp     .pl
.pd:
    mov     rax, 1
    mov     rsi, rbx
    mov     rdi, 1
    syscall
    mov     rax, 1
    lea     rsi, [nl]
    mov     rdi, 1
    mov     rdx, 1
    syscall
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

section .rodata
m_parse: db "canned json failed to parse", 0
m_null:  db "(null)", 0
k_debug_sd: db "streamingData", 0
k_debug_af: db "adaptiveFormats", 0
k_debug_mt: db "mimeType", 0
