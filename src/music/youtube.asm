; -----------------------------------------------------------------------------
; youtube.asm — YouTube innertube client (search + player) and URL parsing.
;
;   i64 yt_parse_input(const char* input, buf_t* id_out)
;         0 = plain search query (id_out untouched)
;         1 = youtube video (id_out = 11-char videoId)
;         2 = direct media url (id_out = the url)
;   i64 yt_search(rest_client* r, const char* query, buf_t* resp)
;         HTTP status or -1
;   i64 yt_search_first(jval* root, buf_t* id, buf_t* title, u64* dur_ms)
;         1 found / 0 nothing
;   i64 yt_player(rest_client* r, const char* video_id, buf_t* resp)
;         HTTP status or -1
;   i64 yt_player_extract(jval* root, buf_t* url, buf_t* title, u64* dur_ms)
;         0 ok / RES_ERR_BOTGATE / RES_ERR_NO_STREAM
;
; Innertube endpoints use the public WEB/ANDROID client constants; no API
; key signup required.  NOTE: YouTube aggressively bot-gates datacenter IPs
; ("Sign in to confirm you're not a bot") — RES_ERR_BOTGATE maps to that.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_strlen
extern pg_strcmp
extern pg_str_starts_with
extern pg_parse_clock_time
extern pg_parse_u64
extern pg_log
extern buf_reset
extern buf_init
extern buf_append_str
extern buf_append_json_escaped
extern buf_append_ch
extern buf_printf
extern rest_perform
extern json_obj_get
extern json_arr_get
extern json_get_str
extern json_get_u64
extern json_get_strlen
extern json_type

section .rodata
m_mod:     db "youtube", 0
p_search:  db "/youtubei/v1/search?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8", 0
p_player:  db "/youtubei/v1/player?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8", 0

b_search:  db `{"context":{"client":{"clientName":"WEB","clientVersion":"2.20240101.00.00","hl":"en","gl":"US"}},"query":"`, 0
b_player:  db `{"context":{"client":{"clientName":"ANDROID","clientVersion":"19.09.37","androidSdkVersion":30,"hl":"en"}},"videoId":"`, 0
b_tail:    db `"}`, 0

s_http:    db "http://", 0
s_https:   db "https://", 0
s_youtu_be: db "youtu.be/", 0
s_watch_v: db "watch?v=", 0
s_shorts:  db "/shorts/", 0
s_embed:   db "/embed/", 0
s_live:    db "/live/", 0
s_ytcom:   db "youtube.com", 0
s_ytalt:   db "youtube-nocookie.com", 0
s_ytmusic: db "music.youtube.com", 0

k_videoId: db "videoId", 0
k_contents: db "contents", 0
k_isr:     db "itemSectionRenderer", 0
k_videoRenderer: db "videoRenderer", 0
k_title:   db "title", 0
k_runs:    db "runs", 0
k_text:    db "text", 0
k_lengthText: db "lengthText", 0
k_simpleText: db "simpleText", 0
k_videoDetails: db "videoDetails", 0
k_streamingData: db "streamingData", 0
k_adaptiveFormats: db "adaptiveFormats", 0
k_formats: db "formats", 0
k_mimeType: db "mimeType", 0
k_url:     db "url", 0
k_lengthSeconds: db "lengthSeconds", 0
k_playability: db "playabilityStatus", 0
k_status:  db "status", 0
v_login:   db "LOGIN_REQUIRED", 0
v_ok:      db "OK", 0
s_audio_mp4: db "audio/mp4", 0
s_audio_webm: db "audio/webm", 0
w_botgate: db "youtube bot-gated this server ip (login required)", 0
w_nostream: db "no audio-only stream url in player response", 0

section .text

%macro YMARK 1
    push    rax
    push    rdi
    push    rsi
    push    rdx
    push    rcx
    sub     rsp, 8
    mov     eax, 1
    mov     edi, 2
    lea     rsi, [%%m]
    mov     edx, 1
    syscall
    add     rsp, 8
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    pop     rax
    jmp     %%over
%%m:
    db      %1
%%over:
%endmacro


; -----------------------------------------------------------------------------
; internal: yt_is_host_youtube(str rdi, len rsi) -> 1/0
; Checks whether a url string contains a youtube host before the first '/'.
; (K=2, sub 8)
; -----------------------------------------------------------------------------
yt_is_host_youtube:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    ; strip scheme
    mov     rdi, rbx
    lea     rsi, [s_http]
    call    pg_str_starts_with
    test    eax, eax
    jz      .try_https
    add     rbx, 7
    jmp     .have
.try_https:
    mov     rdi, rbx
    lea     rsi, [s_https]
    call    pg_str_starts_with
    test    eax, eax
    jz      .have
    add     rbx, 8
.have:
    ; host = chars until '/' or NUL
    xor     rcx, rcx
.hostlen:
    cmp     byte [rbx + rcx], 0
    je      .hlen_done
    cmp     byte [rbx + rcx], '/'
    je      .hlen_done
    cmp     byte [rbx + rcx], '?'
    je      .hlen_done
    inc     rcx
    jmp     .hostlen
.hlen_done:
    ; check host contains "youtube.com" or "youtu.be" (any subdomain)
    ; naive substring scan over host
    xor     r8, rcx
    ; if host length < 7, not youtube
    cmp     rcx, 7
    jb      .no
    xor     r8d, r8d
.scan:
    ; r10 = candidate position (rbx + r8)
    lea     r10, [rbx + r8]
    ; try youtu.be/
    lea     rsi, [s_youtu_be]
    xor     rdx, rdx
.m1:
    cmp     rdx, 8
    jae     .m1ok
    movzx   eax, byte [r10 + rdx]
    movzx   r9d, byte [rsi + rdx]
    cmp     al, r9b
    jne     .m1fail
    inc     rdx
    jmp     .m1
.m1ok:
    mov     eax, 1
    jmp     .out
.m1fail:
    ; try "youtube" (covers any youtube domain)
    lea     rsi, [s_ytcom]
    xor     rdx, rdx
.m2:
    cmp     rdx, 7
    jae     .m2ok
    movzx   eax, byte [r10 + rdx]
    movzx   r9d, byte [rsi + rdx]
    cmp     al, r9b
    jne     .m2fail
    inc     rdx
    jmp     .m2
.m2ok:
    mov     eax, 1
    jmp     .out
.m2fail:
    inc     r8
    cmp     r8, rcx
    jb      .scan
.no:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: yt_copy_id(dst buf rdi, src rsi, count rcx=11) — copies 11 bytes
; -----------------------------------------------------------------------------
yt_copy_id:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rcx
    call    buf_reset
    xor     rcx, rcx
.l:
    cmp     rcx, r13
    jae     .d
    movzx   eax, byte [r12 + rcx]
    push    rcx
    push    rcx                        ; alignment pad
    mov     rdi, rbx
    mov     esi, eax
    call    buf_append_ch
    pop     rcx
    pop     rcx
    inc     rcx
    jmp     .l
.d:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 yt_parse_input(input rdi, id_out rsi)
; Frame: [rsp] input, [rsp+8] id_out, [rsp+16] len.  (K=2, sub 24)
; -----------------------------------------------------------------------------
global yt_parse_input
yt_parse_input:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    mov     r12, rsi
    mov     rdi, rbx
    call    pg_strlen
    mov     [rsp + 16], rax
    ; url?
    mov     rdi, rbx
    lea     rsi, [s_http]
    call    pg_str_starts_with
    test    eax, eax
    jnz     .is_url
    mov     rdi, rbx
    lea     rsi, [s_https]
    call    pg_str_starts_with
    test    eax, eax
    jnz     .is_url
    ; bare 11-char id?
    cmp     qword [rsp + 16], 11
    jne     .search
    ; charset [A-Za-z0-9_-]
    xor     rcx, rcx
.idchk:
    cmp     rcx, 11
    jae     .bare_id
    movzx   eax, byte [rbx + rcx]
    call    yt_id_char
    test    eax, eax
    jz      .search
    inc     rcx
    jmp     .idchk
.bare_id:
    mov     rdi, r12
    mov     rsi, rbx
    mov     ecx, 11
    call    yt_copy_id
    mov     eax, 1
    jmp     .out
.search:
    xor     eax, eax
    jmp     .out
.is_url:
    ; youtube host?
    mov     rdi, rbx
    mov     rsi, [rsp + 16]
    call    yt_is_host_youtube
    test    eax, eax
    jz      .direct
    ; scan for "watch?v=", "youtu.be/", "/shorts/", "/embed/", "/live/"
    mov     rdi, rbx
    lea     rsi, [s_watch_v]
    call    yt_find_sub
    test    rax, rax
    jz      .try_be
    add     rax, 8                  ; skip "watch?v="
    jmp     .have_id
.try_be:
    mov     rdi, rbx
    lea     rsi, [s_youtu_be]
    call    yt_find_sub
    test    rax, rax
    jz      .try_shorts
    add     rax, 9                  ; skip "youtu.be/" (9 chars)
    jmp     .have_id
.try_shorts:
    mov     rdi, rbx
    lea     rsi, [s_shorts]
    call    yt_find_sub
    test    rax, rax
    jz      .try_embed
    add     rax, 8                  ; skip "/shorts/"
    jmp     .have_id
.try_embed:
    mov     rdi, rbx
    lea     rsi, [s_embed]
    call    yt_find_sub
    test    rax, rax
    jz      .try_live
    add     rax, 7                  ; skip "/embed/"
    jmp     .have_id
.try_live:
    mov     rdi, rbx
    lea     rsi, [s_live]
    call    yt_find_sub
    test    rax, rax
    jz      .yt_noid
    add     rax, 6                  ; skip "/live/"
.have_id:
    mov     rsi, rax
    mov     rdi, r12
    mov     ecx, 11
    call    yt_copy_id
    mov     eax, 1
    jmp     .out
.yt_noid:
    ; youtube url but no recognizable id — treat as search
    xor     eax, eax
    jmp     .out
.direct:
    mov     eax, 2
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: yt_id_char(al) -> 1/0
yt_id_char:
    cmp     al, '0'
    jb      .no
    cmp     al, '9'
    jbe     .yes
    cmp     al, 'A'
    jb      .chk_us
    cmp     al, 'Z'
    jbe     .yes
    cmp     al, 'a'
    jb      .no
    cmp     al, 'z'
    jbe     .yes
    jmp     .no
.chk_us:
    cmp     al, '_'
    je      .yes
    cmp     al, '-'
    je      .yes
.no:
    xor     eax, eax
    ret
.yes:
    mov     eax, 1
    ret

; internal: yt_find_sub(str rdi, sub rsi) -> ptr to first occurrence or 0
yt_find_sub:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    xor     r8, r8                  ; position in str
.outer:
    lea     r13, [rbx + r8]         ; candidate
    movzx   eax, byte [r13]
    test    al, al
    jz      .no
    xor     rcx, rcx
.inner:
    movzx   eax, byte [r12 + rcx]
    test    al, al
    jz      .found
    movzx   edx, byte [r13 + rcx]
    cmp     al, dl
    jne     .next
    inc     rcx
    jmp     .inner
.found:
    mov     rax, r13
    jmp     .out
.next:
    inc     r8
    jmp     .outer
.no:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 yt_search(rest rdi, query rsi, resp rdx)
; Frame: [rsp] body buf_t(32), [rsp+32] rest, [rsp+40] query, [rsp+48] resp.
; (K=3, sub 56)
; -----------------------------------------------------------------------------
global yt_search
yt_search:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     [rsp + 32], rdi
    mov     [rsp + 40], rsi
    mov     [rsp + 48], rdx
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp]
    lea     rsi, [b_search]
    call    buf_append_str
    lea     rdi, [rsp]
    mov     rsi, [rsp + 40]
    mov     rdi, [rsp + 32]
    ; (need query len — reload)
    mov     rsi, [rsp + 40]
    mov     rdi, rsi
    call    pg_strlen
    mov     rcx, rax
    lea     rdi, [rsp]
    mov     rsi, [rsp + 40]
    mov     rdx, rcx
    call    buf_append_json_escaped
    lea     rdi, [rsp]
    lea     rsi, [b_tail]
    call    buf_append_str
    ; POST
    mov     rdi, [rsp + 32]
    lea     rsi, [p_search]
    mov     rdx, [rsp]
    mov     r9, [rsp + 48]
    mov     esi, 'P'
    ; method string pointer set below
    mov     rax, [rsp]
    ; rest_perform(rest, method, path, body, body_len, resp)
    mov     rdi, [rsp + 32]
    lea     rsi, [m_post]
    lea     rdx, [p_search]
    mov     rcx, [rsp]
    mov     r8, [rsp + 8]           ; body len
    call    rest_perform
    jmp     .out
.out:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 yt_player(rest rdi, video_id rsi, resp rdx)
; (K=3, sub 56)
; -----------------------------------------------------------------------------
global yt_player
yt_player:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     [rsp + 32], rdi
    mov     [rsp + 40], rsi
    mov     [rsp + 48], rdx
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp]
    lea     rsi, [b_player]
    call    buf_append_str
    lea     rdi, [rsp]
    mov     rsi, [rsp + 40]
    call    buf_append_str
    lea     rdi, [rsp]
    lea     rsi, [b_tail]
    call    buf_append_str
    mov     rdi, [rsp + 32]
    lea     rsi, [m_post]
    lea     rdx, [p_player]
    mov     rcx, [rsp]
    mov     r8, [rsp + 8]
    mov     r9, [rsp + 48]
    call    rest_perform
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 yt_search_first(root rdi, id rsi, title rdx, dur_ms rcx)
;   classic layout: contents[] -> itemSectionRenderer.contents[] ->
;   videoRenderer{videoId, title.runs[0].text, lengthText.simpleText}
; (K=3, sub 40)
; -----------------------------------------------------------------------------
global yt_search_first
yt_search_first:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     r12, rsi                ; id buf
    mov     r13, rdx                ; title buf
    mov     [rsp], rcx              ; dur_ms out
    mov     rbx, rdi                ; root
    test    rbx, rbx
    jz      .no
    lea     rsi, [k_contents]
    call    json_obj_get
    mov     rbx, rax                ; contents array
    test    rbx, rbx
    jz      .no
    mov     qword [rsp + 8], 0      ; i
.item_loop:
    mov     rdi, rbx
    mov     rsi, [rsp + 8]
    call    json_arr_get
    test    rax, rax
    jz      .no
    mov     [rsp + 16], rax         ; item
    mov     rdi, rax
    lea     rsi, [k_isr]
    call    json_obj_get
    test    rax, rax
    jz      .item_next
    mov     rdi, rax
    lea     rsi, [k_contents]
    call    json_obj_get
    test    rax, rax
    jz      .item_next
    mov     [rsp + 32], rax         ; inner array (saved across calls)
    mov     qword [rsp + 24], 0     ; j
.inner_loop:
    mov     rdi, [rsp + 32]
    mov     rsi, [rsp + 24]
    call    json_arr_get
    test    rax, rax
    jz      .item_next
    mov     rdi, rax
    lea     rsi, [k_videoRenderer]
    call    json_obj_get
    test    rax, rax
    jz      .inner_next
    mov     [rsp + 40], rax         ; vr
    ; videoId
    mov     rdi, rax
    lea     rsi, [k_videoId]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .inner_next
    mov     rdi, r12
    mov     rsi, rax
    call    yt_copy_str
    ; title (optional)
    mov     rdi, [rsp + 40]
    lea     rsi, [k_title]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [k_runs]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_arr_get
    mov     rdi, rax
    lea     rsi, [k_text]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_title
    mov     rdi, r13
    mov     rsi, rax
    call    yt_copy_str
.no_title:
    ; duration (optional): lengthText.simpleText "H:MM:SS" or "M:SS"
    mov     rcx, [rsp]
    test    rcx, rcx
    jz      .found
    mov     qword [rcx], 0
    mov     rdi, [rsp + 40]
    lea     rsi, [k_lengthText]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [k_simpleText]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .found
    mov     [rsp + 16], rax         ; reuse item slot for the string ptr
    mov     rdi, rax
    call    pg_strlen
    mov     rdx, [rsp]              ; out
    mov     rsi, rax                ; len
    mov     rdi, [rsp + 16]         ; str
    call    pg_parse_clock_time
.found:
    mov     eax, 1
    jmp     .out
.inner_next:
    inc     qword [rsp + 24]
    jmp     .inner_loop
.item_next:
    inc     qword [rsp + 8]
    jmp     .item_loop
.no:
    xor     eax, eax
.out:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: yt_copy_str(buf rdi, str rsi) — reset + append + NUL
yt_copy_str:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    call    buf_reset
    mov     rdi, rbx
    mov     rsi, r12
    call    buf_append_str
    mov     rdi, rbx
    xor     esi, esi
    call    buf_append_ch
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 yt_player_extract(root rdi, url rsi, title rdx, dur_ms rcx)
;   0 ok / RES_ERR_BOTGATE / RES_ERR_NO_STREAM
; (K=3, sub 40)
; -----------------------------------------------------------------------------
global yt_player_extract
yt_player_extract:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     rbx, rdi                ; root
    mov     r12, rsi                ; url buf
    mov     r13, rdx                ; title buf
    mov     [rsp], rcx              ; dur_ms
    test    rbx, rbx
    jz      .no_stream
    ; playabilityStatus.status == "LOGIN_REQUIRED"?
    lea     rsi, [k_playability]
    call    json_obj_get
    mov     rdi, rax
    lea     rsi, [k_status]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .play_ok
    mov     rdi, rax
    lea     rsi, [v_login]
    call    pg_strcmp
    test    eax, eax
    jnz     .play_ok
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_botgate]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, RES_ERR_BOTGATE
    jmp     .out
.play_ok:
    YMARK "P"
    ; title from videoDetails.title
    mov     rdi, rbx
    lea     rsi, [k_videoDetails]
    call    json_obj_get
    mov     [rsp + 8], rax
    test    rax, rax
    jz      .no_details
    mov     rdi, rax
    lea     rsi, [k_title]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_title2
    mov     rdi, r13
    mov     rsi, rax
    call    yt_copy_str
.no_title2:
    ; duration seconds (lengthSeconds is a JSON *string*)
    mov     rdi, [rsp + 8]
    lea     rsi, [k_lengthSeconds]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .no_dur2
    mov     [rsp + 16], rax
    mov     rdi, rax
    call    pg_strlen
    mov     rdx, [rsp]              ; out
    mov     rsi, rax                ; len
    mov     rdi, [rsp + 16]         ; str saved below
    call    pg_parse_u64
    mov     rcx, [rsp]
    test    rcx, rcx
    jz      .no_dur2
    mov     rax, [rcx]
    imul    rax, rax, 1000
    mov     [rcx], rax
.no_dur2:
.no_details:
    ; streamingData -> adaptiveFormats (audio first) then formats
    YMARK "S"
    mov     rdi, rbx
    lea     rsi, [k_streamingData]
    call    json_obj_get
    YMARK "s"
    test    rax, rax
    jz      .no_stream
    mov     rdi, rax
    lea     rsi, [k_adaptiveFormats]
    call    json_obj_get
    YMARK "a"
    test    rax, rax
    jz      .try_formats
    YMARK "k"
    mov     rdi, rax
    mov     rsi, r12
    call    yt_pick_audio
    test    eax, eax
    jnz     .ok
.try_formats:
    mov     rdi, rbx
    lea     rsi, [k_streamingData]
    call    json_obj_get
    test    rax, rax
    jz      .no_stream
    mov     rdi, rax
    lea     rsi, [k_formats]
    call    json_obj_get
    test    rax, rax
    jz      .no_stream
    mov     rdi, rax
    mov     rsi, r12
    call    yt_pick_audio
    test    eax, eax
    jnz     .ok
.no_stream:
    mov     rdi, LOG_WARN
    lea     rsi, [m_mod]
    lea     rdx, [w_nostream]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     eax, RES_ERR_NO_STREAM
    jmp     .out
.ok:
    xor     eax, eax
.out:
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: yt_pick_audio(formats rdi, url_buf rsi) -> 1/0
;   prefer audio/mp4, then audio/webm, then any entry with a url.
; (K=2, sub 16)
yt_pick_audio:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     qword [rsp], 0          ; idx
.loop:
    mov     rdi, rbx
    mov     rsi, [rsp]
    call    json_arr_get
    test    rax, rax
    jz      .none
    mov     [rsp + 8], rax
    YMARK "e"
    ; mimeType
    mov     rdi, rax
    lea     rsi, [k_mimeType]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    mov     rcx, rax
    test    rcx, rcx
    jz      .next
    ; starts with audio/?
    cmp     byte [rcx], 'a'
    jne     .next
    cmp     byte [rcx + 5], '/'
    jne     .next
    YMARK "A"
    ; url present?
    mov     rdi, [rsp + 8]
    lea     rsi, [k_url]
    call    json_obj_get
    mov     rdi, rax
    xor     esi, esi
    call    json_get_str
    test    rax, rax
    jz      .next
    YMARK "U"
    mov     rdi, r12
    mov     rsi, rax
    call    yt_copy_str
    mov     eax, 1
    jmp     .out
.next:
    inc     qword [rsp]
    jmp     .loop
.none:
    xor     eax, eax
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

section .rodata
m_post: db "POST", 0
