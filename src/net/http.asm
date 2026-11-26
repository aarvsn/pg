; -----------------------------------------------------------------------------
; http.asm — minimal HTTP/1.1 client over TLS (request builder + response
; parser).  Pure parse/decode helpers are exported for offline unit tests.
;
;   i64 http_url_split(url, buf_t* host, buf_t* path)      -> port / -1
;   i32 http_hdr_lookup(raw, hdr_end, name, &off, &len)    -> 1 / 0
;   i64 http_parse_response(raw, len, &status, &boff, &blen, &mode)
;        >=0 total bytes / -1 malformed / -2 incomplete
;   i64 http_decode_chunked(raw, len, off, buf_t* out)     -> 0 / -1 / -2
;   i64 http_request(t, method, path, extra_hdrs, ctype,
;                    body, body_len, resp, timeout_ms)     -> status / -1 / -2
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_strlen
extern pg_log
extern pg_now_ms
extern buf_init
extern buf_free
extern buf_reset
extern buf_append
extern buf_append_str
extern buf_append_ch
extern buf_printf
extern tls_write_d
extern tls_read_d

%define HTTP_READ_CHUNK   16384

section .rodata
m_mod:     db "http", 0
ua_fmt:     db `pg/1.0 (discord music bot; x86-64 asm)`, 0
hdr_host:   db `Host: %s`, 13, 10, 0
hdr_ua:     db `User-Agent: `, 0
req_line:   db `%s %s HTTP/1.1`, 13, 10, 0
hdr_ctype:  db `Content-Type: %s`, 13, 10, 0
hdr_clen:   db `Content-Length: %u`, 13, 10, 0
empty_line: db 13, 10, 0
n_content_length: db "content-length", 0
n_transfer:  db "transfer-encoding", 0
v_chunked:   db "chunked", 0
e_build:     db "request build failed", 0
e_send:      db "request send failed", 0
e_recv:      db "response read failed rc=%d", 0
e_parse:     db "malformed response", 0
e_hdr:       db "response headers too large", 0
e_oversize:  db "response exceeds %u bytes", 0
e_chunk:     db "chunked decode failed", 0

diag_sizes: db "HTTP output sizes: headers=%d body=%d", 0

diag_newline: db 10

section .text

; internal: case-insensitive prefix match. rdi=str, rsi=lowercase lit,
; rdx=len -> 1/0
url_pfx:
    xor     rcx, rcx
.l:
    cmp     rcx, rdx
    jae     .ok
    movzx   r8d, byte [rdi + rcx]
    or      r8b, 0x20
    movzx   r9d, byte [rsi + rcx]
    cmp     r8b, r9b
    jne     .no
    inc     rcx
    jmp     .l
.ok:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; -----------------------------------------------------------------------------
; i64 http_url_split(const char* url, buf_t* host, buf_t* path)
;   Splits scheme://host[:port]/path — appends host and path (path always
;   starts with '/'; defaults to '/').  Returns port number or -1.
;   Accepts http/https/ws/wss schemes (case-insensitive).
; Frame: [rsp] url, [rsp+8] host, [rsp+16] path, [rsp+24] cursor.
; 4 pushes + sub 32 (aligned: 8+32+32 → 0 mod 16).
; -----------------------------------------------------------------------------
global http_url_split
http_url_split:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 32
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    ; scheme (longest first)
    mov     rdi, [rsp]
    lea     rsi, [s_https]
    mov     edx, 8
    call    url_pfx
    test    eax, eax
    jnz     .s_https
    mov     rdi, [rsp]
    lea     rsi, [s_http]
    mov     edx, 7
    call    url_pfx
    test    eax, eax
    jnz     .s_http
    mov     rdi, [rsp]
    lea     rsi, [s_wss]
    mov     edx, 6
    call    url_pfx
    test    eax, eax
    jnz     .s_wss
    mov     rdi, [rsp]
    lea     rsi, [s_ws]
    mov     edx, 5
    call    url_pfx
    test    eax, eax
    jnz     .s_ws
    jmp     .fail
.s_https:
    mov     r10, 8
    mov     r12, 443
    jmp     .have_scheme
.s_http:
    mov     r10, 7
    mov     r12, 80
    jmp     .have_scheme
.s_wss:
    mov     r10, 6
    mov     r12, 443
    jmp     .have_scheme
.s_ws:
    mov     r10, 5
    mov     r12, 80
.have_scheme:
    ; cursor = url + scheme_len (past "//")
    mov     rax, [rsp]
    add     rax, r10
    mov     [rsp + 24], rax
    ; host: until ':' '/' or NUL
    mov     rcx, rax                 ; host start
    mov     rdx, rax                 ; scan
.hscan:
    movzx   r8d, byte [rdx]
    test    r8b, r8b
    jz      .host_end
    cmp     r8b, ':'
    je      .host_port
    cmp     r8b, '/'
    je      .host_end
    inc     rdx
    jmp     .hscan
.host_end:
    mov     r9, rdx                  ; host end / path pos
    jmp     .host_out
.host_port:
    mov     r9, rdx
    inc     rdx                      ; past ':'
    mov     r12, 0                   ; port
.pscan:
    movzx   r8d, byte [rdx]
    cmp     r8b, '0'
    jb      .pscan_done
    cmp     r8b, '9'
    ja      .pscan_done
    imul    r12, r12, 10
    sub     r8d, '0'
    add     r12, r8
    inc     rdx
    jmp     .pscan
.pscan_done:
    test    r12, r12
    jz      .fail
.host_out:
    ; rdx = path pointer ('/' or NUL); keep it across the call in r14
    mov     r14, rdx
    ; append host [rcx, r9)
    mov     rdi, [rsp + 8]
    mov     rsi, rcx
    mov     rdx, r9
    sub     rdx, rcx
    call    buf_append
    ; path
    cmp     byte [r14], '/'
    je      .path_from
    lea     r14, [url_default_path]
.path_from:
    mov     rdi, r14
    call    pg_strlen
    mov     rdi, [rsp + 16]
    mov     rsi, r14
    mov     rdx, rax
    call    buf_append
    mov     rax, r12
    jmp     .out
.fail:
    mov     rax, -1
.out:
    add     rsp, 32
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
section .rodata
s_https: db "https://"
s_http:  db "http://"
s_wss:   db "wss://"
s_ws:    db "ws://"
url_default_path: db "/", 0
section .text

; -----------------------------------------------------------------------------
; i32 http_hdr_lookup(const u8* raw, u64 hdr_end, const char* name,
;                     u64* val_off, u64* val_len)
;   Case-insensitive header lookup in the header block [raw, raw+hdr_end).
;   The status line is skipped.  Returns 1 found (val_off/val_len exclude
;   leading/trailing OWS) or 0.
; Frame: [rsp] raw, [rsp+8] hdr_end, [rsp+16] name, [rsp+24] val_off,
;        [rsp+32] val_len, [rsp+40] cursor, [rsp+48] name_len.
; 5 pushes + sub 56 (8+40+56=104 → 8 mod 16 → sub 56 → 0). Wait: entry 8,
; push rbp 0, 5 pushes → 0-40 → 8; sub 56 → 8-56=-48 → 0 mod 16. OK.
; -----------------------------------------------------------------------------
global http_hdr_lookup
http_hdr_lookup:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8
    ; name_len
    mov     rdi, rdx
    call    pg_strlen
    mov     [rsp + 48], rax
    ; skip status line
    mov     rax, [rsp]
    mov     rcx, [rsp + 8]
    add     rcx, rax                 ; raw + hdr_end
    add     rcx, 2                   ; last header line's CRLF lives at hdr_end
.line_loop:
    ; find \r\n from rax up to hdr_end
    mov     rdx, rax
.find_crlf:
    cmp     rdx, rcx
    jae     .not_found
    cmp     byte [rdx], 13
    jne     .next_char
    cmp     byte [rdx + 1], 10
    je      .crlf_found
.next_char:
    inc     rdx
    jmp     .find_crlf
.crlf_found:
    ; line = [rax, rdx); next = rdx + 2
    mov     r8, rdx                  ; line end
    lea     r9, [rdx + 2]            ; next line start
    ; empty line → end of headers
    cmp     r8, rax
    je      .not_found
    ; compare name
    mov     r10, [rsp + 48]          ; name_len
    mov     rdx, rax                 ; line cursor
    mov     rsi, [rsp + 16]          ; name
    xor     r11, r11                 ; idx
.ncmp:
    cmp     r11, r10
    jae     .name_ok
    ; bounds: line cursor must stay < line end
    cmp     rdx, r8
    jae     .line_next
    movzx   edi, byte [rdx]
    or      dil, 0x20
    movzx   ebx, byte [rsi + r11]
    or      bl, 0x20
    cmp     dil, bl
    jne     .line_next
    inc     rdx
    inc     r11
    jmp     .ncmp
.name_ok:
    cmp     rdx, r8
    jae     .line_next
    cmp     byte [rdx], ':'
    jne     .line_next
    inc     rdx                      ; past ':'
    ; skip OWS
.owsl:
    cmp     rdx, r8
    jae     .val_done
    movzx   eax, byte [rdx]
    cmp     al, ' '
    je      .owss
    cmp     al, 9
    jne     .val_start
.owss:
    inc     rdx
    jmp     .owsl
.val_start:
    ; trim trailing OWS: end = r8, walk back
    mov     rdi, r8
.triml:
    cmp     rdi, rdx
    jbe     .val_done
    movzx   eax, byte [rdi - 1]
    cmp     al, ' '
    je      .trims
    cmp     al, 9
    jne     .trim_done
.trims:
    dec     rdi
    jmp     .triml
.trim_done:
.val_done:
    ; store value span [rdx, rdi) as offsets/length
    mov     rax, [rsp + 24]
    mov     rcx, [rsp]
    sub     rdx, rcx                ; start offset
    mov     [rax], rdx
    sub     rdi, rcx                ; end offset
    mov     rax, [rsp + 32]
    sub     rdi, rdx                ; length
    mov     [rax], rdi
    mov     eax, 1
    jmp     .out
.line_next:
    mov     rax, r9
    mov     rcx, [rsp + 8]
    add     rcx, [rsp]               ; raw + hdr_end
    add     rcx, 2
    cmp     rax, rcx
    jae     .not_found
    jmp     .line_loop
.not_found:
    xor     eax, eax
.out:
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; http_find_hdr_end: find CRLFCRLF in [raw, raw+len) -> offset or -1
;   rdi = raw, rsi = len   (exported for ws.asm)
; -----------------------------------------------------------------------------
global http_find_hdr_end
http_find_hdr_end:
    test    rsi, rsi
    jz      .none
    xor     rdx, rdx
    lea     rcx, [rsi - 3]
    cmp     rdx, rcx
    ja      .none
.loop:
    cmp     byte [rdi + rdx], 13
    jne     .adv
    cmp     byte [rdi + rdx + 1], 10
    jne     .adv
    cmp     byte [rdi + rdx + 2], 13
    jne     .adv
    cmp     byte [rdi + rdx + 3], 10
    je      .found
.adv:
    inc     rdx
    cmp     rdx, rcx
    jbe     .loop
.none:
    mov     rax, -1
    ret
.found:
    mov     rax, rdx
    ret

; -----------------------------------------------------------------------------
; i64 http_parse_response(const u8* raw, u64 len, i32* status, u64* body_off,
;                         u64* body_len, i32* mode)
;   rax >= 0 : complete; total response bytes.
;   rax = -1 : malformed.  rax = -2 : need more data.
; Frame: [rsp] raw [rsp+8] len [rsp+16] status [rsp+24] body_off
;        [rsp+32] body_len [rsp+40] mode [rsp+48] hdr_end [rsp+56] tmpv_off
;        [rsp+64] tmpv_len
; 4 pushes + sub 72 (8+32+72=112 → 0 mod 16 ✓).
; -----------------------------------------------------------------------------
global http_parse_response
http_parse_response:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 80
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     [rsp + 24], rcx
    mov     [rsp + 32], r8
    mov     [rsp + 40], r9
    ; need at least 12 bytes for the status line
    cmp     rsi, 16
    jb      .incomplete
    ; status line sanity: "HTTP/1.x NNN"
    mov     rax, [rsp]
    cmp     dword [rax], 0x50545448       ; "HTTP" LE
    jne     .malformed
    cmp     byte [rax + 4], '/'
    jne     .malformed
    cmp     byte [rax + 5], '1'
    jne     .malformed
    cmp     byte [rax + 6], '.'
    jne     .malformed
    cmp     byte [rax + 8], ' '
    jne     .malformed
    ; 3-digit status
    movzx   edx, byte [rax + 9]
    sub     edx, '0'
    cmp     edx, 9
    ja      .malformed
    mov     r10d, edx
    movzx   edx, byte [rax + 10]
    sub     edx, '0'
    cmp     edx, 9
    ja      .malformed
    imul    r10d, r10d, 10
    add     r10d, edx
    movzx   edx, byte [rax + 11]
    sub     edx, '0'
    cmp     edx, 9
    ja      .malformed
    imul    r10d, r10d, 10
    add     r10d, edx
    mov     rax, [rsp + 16]
    mov     [rax], r10d
    ; find header end
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    call    http_find_hdr_end
    cmp     rax, 0
    jl      .no_hdr_end
    mov     [rsp + 48], rax                 ; hdr_end (offset of CRLFCRLF)
    mov     rbx, rax                        ; hdr_end
    ; lookup transfer-encoding
    mov     rdi, [rsp]
    mov     rsi, rbx
    lea     rdx, [n_transfer]
    lea     rcx, [rsp + 56]
    lea     r8, [rsp + 64]
    call    http_hdr_lookup
    test    eax, eax
    jz      .not_chunked_hdr
    ; value contains "chunked"?
    mov     rdi, [rsp]
    add     rdi, [rsp + 56]                 ; value ptr
    mov     rsi, [rsp + 64]                 ; value len
    call    http_span_contains_ci_chunked
    test    eax, eax
    jnz     .chunked
.not_chunked_hdr:
    ; lookup content-length
    mov     rdi, [rsp]
    mov     rsi, rbx
    lea     rdx, [n_content_length]
    lea     rcx, [rsp + 56]
    lea     r8, [rsp + 64]
    call    http_hdr_lookup
    test    eax, eax
    jz      .mode_eof
    ; parse u64 value
    mov     rdi, [rsp]
    add     rdi, [rsp + 56]
    mov     rsi, [rsp + 64]
    call    http_parse_dec_span
    cmp     rax, 0
    jl      .malformed
    mov     r12, rax                        ; content length
    ; body_off = hdr_end + 4
    lea     r13, [rbx + 4]
    ; need len >= body_off + cl
    mov     rax, [rsp + 8]
    sub     rax, r13
    cmp     rax, r12
    jb      .incomplete
    ; complete
    mov     rax, [rsp + 24]
    mov     [rax], r13
    mov     rax, [rsp + 32]
    mov     [rax], r12
    mov     rax, [rsp + 40]
    mov     dword [rax], HTTP_MODE_CL
    lea     rax, [r13 + r12]
    jmp     .out
.chunked:
    mov     r13, rbx
    add     r13, 4                          ; body_off
    ; walk chunks to find total
    mov     rdi, [rsp]
    mov     rsi, [rsp + 8]
    mov     rdx, r13
    call    http_chunked_total
    cmp     rax, 0
    jge     .chunked_ok
    jmp     .out                            ; propagate -1 / -2
.chunked_ok:
    mov     [rsp + 48], rax                 ; total
    mov     rax, [rsp + 24]
    mov     [rax], r13
    mov     rax, [rsp + 40]
    mov     dword [rax], HTTP_MODE_CHUNKED
    ; body_len (raw span) = total - body_off
    mov     rax, [rsp + 48]
    sub     rax, r13
    mov     rcx, [rsp + 32]
    mov     [rcx], rax
    mov     rax, [rsp + 48]
    jmp     .out
.mode_eof:
    mov     r13, rbx
    add     r13, 4
    mov     rax, [rsp + 24]
    mov     [rax], r13
    mov     rax, [rsp + 8]
    sub     rax, r13
    mov     rcx, [rsp + 32]
    mov     [rcx], rax
    mov     rax, [rsp + 40]
    mov     dword [rax], HTTP_MODE_EOF
    jmp     .incomplete                     ; EOF mode completes at close
.no_hdr_end:
    ; headers not terminated yet — too large?
    cmp     qword [rsp + 8], 65536
    jae     .malformed
    jmp     .incomplete
.malformed:
    mov     rax, -1
    jmp     .out
.incomplete:
    mov     rax, -2
.out:
    add     rsp, 80
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: rdi = ptr, rsi = len — value contains "chunked" (ci)? 1/0
http_span_contains_ci_chunked:
    cmp     rsi, 7
    jb      .no
    lea     rcx, [rsi - 7]              ; last valid start offset
    xor     rdx, rdx                    ; pos
.pos:
    xor     r8, r8
    lea     r10, [rdi + rdx]            ; base
.chr:
    movzx   eax, byte [r10 + r8]
    or      al, 0x20
    movzx   r9d, byte [v_chunked + r8]
    cmp     al, r9b
    jne     .next_pos
    inc     r8
    cmp     r8, 7
    jb      .chr
    mov     eax, 1
    ret
.next_pos:
    inc     rdx
    cmp     rdx, rcx
    jbe     .pos
.no:
    xor     eax, eax
    ret

; internal: parse decimal span -> u64 or -1. rdi = ptr, rsi = len.
http_parse_dec_span:
    test    rsi, rsi
    jz      .bad
    xor     rax, rax
    xor     rcx, rcx
.loop:
    cmp     rcx, rsi
    jae     .done
    movzx   edx, byte [rdi + rcx]
    cmp     dl, '0'
    jb      .done
    cmp     dl, '9'
    ja      .done
    imul    rax, rax, 10
    sub     edx, '0'
    add     rax, rdx
    inc     rcx
    jmp     .loop
.done:
    test    rcx, rcx
    jz      .bad
    ret
.bad:
    mov     rax, -1
    ret

; internal: walk chunked stream; rdi=raw, rsi=len, rdx=off
;   rax >= 0 : total bytes (incl. terminator) of complete chunked body
;   rax = -1 : malformed; rax = -2 : incomplete
http_chunked_total:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi                 ; raw
    mov     r12, rsi                 ; len
    mov     r13, rdx                 ; pos
.chunk:
    cmp     r13, r12
    jae     .incomplete
    ; parse hex size line: [r13, eol)
    mov     rax, r13
.find_eol:
    cmp     rax, r12
    jae     .incomplete
    cmp     byte [rbx + rax], 13
    je      .eol
    inc     rax
    jmp     .find_eol
.eol:
    ; parse hex digits from r13 until ';' or eol
    mov     rcx, r13
    xor     r8, r8                   ; size
    xor     r9, r9                   ; digit count
.hex:
    cmp     rcx, rax
    jae     .hex_done
    movzx   edx, byte [rbx + rcx]
    cmp     dl, ';'
    je      .hex_done
    cmp     dl, '0'
    jb      .hex_done
    cmp     dl, '9'
    jbe     .hex_d
    cmp     dl, 'A'
    jb      .hex_done
    cmp     dl, 'F'
    jbe     .hex_u
    cmp     dl, 'a'
    jb      .hex_done
    cmp     dl, 'f'
    ja      .hex_done
    sub     edx, 'a' - 10
    jmp     .hex_acc
.hex_u:
    sub     edx, 'A' - 10
    jmp     .hex_acc
.hex_d:
    sub     edx, '0'
.hex_acc:
    shl     r8, 4
    add     r8, rdx
    inc     r9
    inc     rcx
    jmp     .hex
.hex_done:
    test    r9, r9
    jz      .malformed
    ; consume CRLF after size line
    lea     rdx, [rax + 2]
    cmp     rdx, r12
    ja      .incomplete
    cmp     byte [rbx + rax], 13
    jne     .malformed
    cmp     byte [rbx + rax + 1], 10
    jne     .malformed
    cmp     r8, 0
    je      .last_chunk
    ; skip data + CRLF
    lea     r13, [rdx + r8]
    cmp     r13, r12
    ja      .incomplete
    lea     rcx, [r13 + 2]
    cmp     rcx, r12
    ja      .incomplete
    cmp     byte [rbx + r13], 13
    jne     .malformed
    cmp     byte [rbx + r13 + 1], 10
    jne     .malformed
    mov     r13, rcx
    jmp     .chunk
.last_chunk:
    ; after "0\r\n": optional trailers, then an empty line "\r\n"
    ; if the next two bytes are \r\n → done; else scan lines until empty line
    lea     r13, [rdx]
    cmp     r13, r12
    jae     .incomplete
    ; immediate end?
    lea     rcx, [r13 + 2]
    cmp     rcx, r12
    ja      .maybe_more
    cmp     byte [rbx + r13], 13
    jne     .trailers
    cmp     byte [rbx + r13 + 1], 10
    jne     .trailers
    mov     rax, rcx
    jmp     .out
.maybe_more:
    jmp     .incomplete
.trailers:
    ; read trailer lines until an empty one
    mov     rax, r13
.tr_loop:
    cmp     rax, r12
    jae     .incomplete
    cmp     byte [rbx + rax], 13
    jne     .tr_next
    cmp     byte [rbx + rax + 1], 10
    jne     .tr_next
    ; empty line at rax → total = rax + 2
    lea     rcx, [rax + 2]
    cmp     rcx, r12
    ja      .incomplete
    mov     rax, rcx
    jmp     .out
.tr_next:
    inc     rax
    jmp     .tr_loop
.malformed:
    mov     rax, -1
    jmp     .out
.incomplete:
    mov     rax, -2
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 http_decode_chunked(const u8* raw, u64 len, u64 off, buf_t* out)
;   Appends decoded body to `out`.  0 ok / -1 malformed / -2 incomplete.
; Frame: [rsp] raw [rsp+8] len [rsp+16] off [rsp+24] out [rsp+32] pos
;        [rsp+40] chunk data start (for append)
; 4 pushes + sub 48 (8+32+48=88 → 8 mod 16; sub 48 → 8-48 → 8. BAD)
; → use sub 56: 8-56 = -48 → 0 ✓. Frame [rsp..rsp+47], spare at 48.
; -----------------------------------------------------------------------------
global http_decode_chunked
http_decode_chunked:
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
    mov     [rsp + 32], rdx                 ; pos = off
.chunk:
    mov     rbx, [rsp]
    mov     r12, [rsp + 8]
    mov     r13, [rsp + 32]
    cmp     r13, r12
    jae     .incomplete
    ; find eol of size line
    mov     rax, r13
.find_eol:
    cmp     rax, r12
    jae     .incomplete
    cmp     byte [rbx + rax], 13
    je      .eol
    inc     rax
    jmp     .find_eol
.eol:
    mov     rcx, r13
    xor     r8, r8
    xor     r9, r9
.hex:
    cmp     rcx, rax
    jae     .hex_done
    movzx   edx, byte [rbx + rcx]
    cmp     dl, ';'
    je      .hex_done
    cmp     dl, '0'
    jb      .hex_done
    cmp     dl, '9'
    jbe     .hex_d
    cmp     dl, 'A'
    jb      .hex_done
    cmp     dl, 'F'
    jbe     .hex_u
    cmp     dl, 'a'
    jb      .hex_done
    cmp     dl, 'f'
    ja      .hex_done
    sub     edx, 'a' - 10
    jmp     .hex_acc
.hex_u:
    sub     edx, 'A' - 10
    jmp     .hex_acc
.hex_d:
    sub     edx, '0'
.hex_acc:
    shl     r8, 4
    add     r8, rdx
    inc     r9
    inc     rcx
    jmp     .hex
.hex_done:
    test    r9, r9
    jz      .malformed
    lea     rdx, [rax + 2]
    cmp     rdx, r12
    ja      .incomplete
    cmp     byte [rbx + rax], 13
    jne     .malformed
    cmp     byte [rbx + rax + 1], 10
    jne     .malformed
    cmp     r8, 0
    je      .done
    ; append chunk data [rdx, rdx+r8); keep chunk end in r14 across the call
    lea     r14, [rdx + r8]
    cmp     r14, r12
    ja      .incomplete
    mov     rdi, [rsp + 24]
    lea     rsi, [rbx + rdx]
    mov     rdx, r8
    call    buf_append
    ; skip CRLF after data
    lea     r13, [r14 + 2]
    cmp     r13, r12
    ja      .incomplete
    cmp     byte [rbx + r14], 13
    jne     .malformed
    cmp     byte [rbx + r14 + 1], 10
    jne     .malformed
    mov     [rsp + 32], r13
    jmp     .chunk
.done:
    xor     eax, eax
    jmp     .out
.malformed:
    mov     rax, -1
    jmp     .out
.incomplete:
    mov     rax, -2
.out:
    add     rsp, 48
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 http_request(tls_conn* t, const char* method, const char* path,
;                  const char* extra_headers, const char* content_type,
;                  const void* body, u64 body_len, buf_t* resp,
;                  u64 timeout_ms)
;   Stack args (9 params): body_len [rbp+16], resp [rbp+24], timeout [rbp+32].
;   Returns HTTP status, -1 transport/malformed, -2 timeout.
; Frame: [rsp+0..31]   req buf_t
;        [rsp+32..63]  raw buf_t
;        [rsp+64]      deadline
;        [rsp+72..]    scratch 16 KB
; 6 pushes + sub 16456: 8+48+16456 → 16512; 16512 mod 16 = 0 ✓
; -----------------------------------------------------------------------------
global http_request
http_request:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rbp                     ; 7th push: alignment (6 callee-saved + this)
    sub     rsp, 16512
    mov     rbx, rdi                 ; t
    mov     r12, rsi                 ; method
    mov     r13, rdx                 ; path
    mov     r14, rcx                 ; extra headers
    mov     [rsp + 16456], r8        ; content_type
    mov     [rsp + 16464], r9        ; body
    ; deadline
    call    pg_now_ms
    mov     rcx, [rbp + 40]
    add     rax, rcx
    mov     [rsp + 64], rax
    ; build request
    lea     rdi, [rsp]
    call    buf_init
    lea     rdi, [rsp]
    lea     rsi, [req_line]
    mov     rdx, r12
    mov     rcx, r13
    call    buf_printf
    lea     rdi, [rsp]
    lea     rsi, [hdr_host]
    mov     rdx, [rbx + tls_conn.host]
    call    buf_printf
    lea     rdi, [rsp]
    lea     rsi, [hdr_ua]
    call    buf_append_str
    lea     rdi, [rsp]
    lea     rsi, [ua_fmt]
    call    buf_append_str
    lea     rdi, [rsp]
    mov     esi, 13
    call    buf_append_ch
    lea     rdi, [rsp]
    mov     esi, 10
    call    buf_append_ch
    ; content type + length
    mov     rax, [rsp + 16456]
    test    rax, rax
    jz      .no_body_hdrs
    cmp     qword [rbp + 16], 0
    je      .no_body_hdrs
    lea     rdi, [rsp]
    lea     rsi, [hdr_ctype]
    mov     rdx, rax
    call    buf_printf
    lea     rdi, [rsp]
    lea     rsi, [hdr_clen]
    mov     rdx, [rbp + 16]
    call    buf_printf
.no_body_hdrs:
    test    r14, r14
    jz      .no_extra
    lea     rdi, [rsp]
    mov     rsi, r14
    call    buf_append_str
.no_extra:
    lea     rdi, [rsp]
    lea     rsi, [empty_line]
    call    buf_append_str
    ; body
    mov     rax, [rsp + 16464]
    test    rax, rax
    jz      .no_body
    cmp     qword [rbp + 16], 0
    je      .no_body
    lea     rdi, [rsp]
    mov     rsi, rax
    mov     rdx, [rbp + 16]
    call    buf_append
.no_body:
    ; Request diagnostics disabled: callback paths contain secret tokens.\n    ; send
    mov     rdi, rbx
    mov     rsi, [rsp]               ; req.data
    mov     rdx, [rsp + 8]           ; req.len
    mov     rcx, [rsp + 64]
    call    tls_write_d
    cmp     rax, 0
    jl      .send_fail
    ; read loop
    lea     rdi, [rsp + 32]
    call    buf_init
.rdloop:
    ; cap check
    mov     rax, [rsp + 40]          ; raw.len
    cmp     rax, HTTP_MAX_RESP
    ja      .oversize
    mov     rdi, rbx
    lea     rsi, [rsp + 72]
    mov     rdx, HTTP_READ_CHUNK
    mov     rcx, [rsp + 64]
    call    tls_read_d
    cmp     rax, 0
    jg      .got
    je      .eof
    ; n < 0
    cmp     rax, -2
    je      .timeout
    jmp     .recv_fail
.got:
    mov     rdx, rax
    lea     rdi, [rsp + 32]
    lea     rsi, [rsp + 72]
    call    buf_append
    ; try parse
    mov     rdi, [rsp + 32]          ; raw.data (not the buf_t address!)
    mov     rsi, [rsp + 40]
    lea     rdx, [rsp + 16472]       ; status
    lea     rcx, [rsp + 16480]       ; body_off
    lea     r8, [rsp + 16488]        ; body_len
    lea     r9, [rsp + 16496]        ; mode
    call    http_parse_response
    cmp     rax, 0
    jge     .complete
    cmp     rax, -1
    je      .malformed
    jmp     .rdloop
.eof:
    ; EOF: complete only in EOF mode with some data
    cmp     qword [rsp + 40], 0
    je      .recv_fail
    mov     rdi, [rsp + 32]          ; raw.data
    mov     rsi, [rsp + 40]
    lea     rdx, [rsp + 16472]
    lea     rcx, [rsp + 16480]
    lea     r8, [rsp + 16488]
    lea     r9, [rsp + 16496]
    call    http_parse_response
    cmp     rax, 0
    jge     .complete
    cmp     dword [rsp + 16496], HTTP_MODE_EOF
    je      .complete_eof
    jmp     .recv_fail
.complete_eof:
    ; Copy response headers too (same as normal completion path).
    mov     rax, [rbp + 32]          ; hdr_out
    test    rax, rax
    jz      .eof_no_hdr
    mov     rsi, [rsp + 32]          ; raw.data
    mov     rdx, [rsp + 16480]       ; body_off
    test    rdx, rdx
    jz      .eof_no_hdr
    mov     rdi, rax
    call    buf_append
.eof_no_hdr:
    ; body = rest of raw from body_off
    mov     rdi, [rbp + 24]          ; resp
    mov     rax, [rsp + 16480]
    add     rax, [rsp + 32]          ; raw.data + body_off
    mov     rsi, rax
    mov     rdx, [rsp + 16488]
    call    buf_append
    mov     eax, [rsp + 16472]
    jmp     .cleanup
.complete:
    ; optionally copy the header block (status line + headers)
    mov     rax, [rbp + 32]          ; hdr_out
    test    rax, rax
    jz      .no_hdr_copy
    mov     rsi, [rsp + 32]          ; raw.data
    mov     rdx, [rsp + 16480]       ; body_off
    test    rdx, rdx
    jz      .no_hdr_copy
    mov     rdi, rax
    call    buf_append
.no_hdr_copy:
    cmp     dword [rsp + 16496], HTTP_MODE_CHUNKED
    je      .complete_chunked
    ; CL mode: append span
    mov     rdi, [rbp + 24]
    mov     rax, [rsp + 16480]
    add     rax, [rsp + 32]
    mov     rsi, rax
    mov     rdx, [rsp + 16488]
    call    buf_append
    ; Temporary diagnostic: report copied HTTP response sizes.
    mov     rax, [rbp + 32]
    test    rax, rax
    jz      .diag_no_hdr
    mov     rcx, [rax + buf_t.len]
    jmp     .diag_body
.diag_no_hdr:
    xor     ecx, ecx
.diag_body:
    mov     rax, [rbp + 24]
    test    rax, rax
    jz      .diag_no_body
    mov     r8, [rax + buf_t.len]
    jmp     .diag_log
.diag_no_body:
    xor     r8d, r8d
.diag_log:
    ; TEMP: dump raw response headers directly to stderr.
    mov     rax, [rbp + 32]
    test    rax, rax
    jz      .diag_write_done
    mov     rsi, [rax + buf_t.data]
    mov     rdx, [rax + buf_t.len]
    test    rsi, rsi
    jz      .diag_write_done
    test    rdx, rdx
    jz      .diag_write_done
    mov     eax, 1
    mov     edi, 2
    syscall
    mov     eax, 1
    mov     edi, 2
    lea     rsi, [diag_newline]
    mov     edx, 1
    syscall
.diag_write_done:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [diag_sizes]
    xor     r9d, r9d
    call    pg_log
    mov     eax, [rsp + 16472]
    jmp     .cleanup
.complete_chunked:
    mov     rdi, [rsp + 32]
    mov     rsi, [rsp + 40]
    mov     rdx, [rsp + 16480]
    mov     rcx, [rbp + 24]
    call    http_decode_chunked
    test    rax, rax
    jnz     .chunk_fail
    mov     eax, [rsp + 16472]
    jmp     .cleanup
.chunk_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_chunk]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .cleanup
.send_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_send]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .cleanup
.recv_fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_recv]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .cleanup
.malformed:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_parse]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .cleanup
.oversize:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_oversize]
    mov     rcx, HTTP_MAX_RESP
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
    jmp     .cleanup
.timeout:
    mov     rax, -2
    jmp     .cleanup
.cleanup:
    mov     r15, rax                 ; preserve return value
    lea     rdi, [rsp]
    call    buf_free
    lea     rdi, [rsp + 32]
    call    buf_free
    mov     rax, r15
    add     rsp, 16512
    pop     rbp
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
