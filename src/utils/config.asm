; -----------------------------------------------------------------------------
; config.asm — configuration from an optional .env-style file plus real
; environment variables (environment wins).  Validates on load.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern getenv
extern fopen
extern fread
extern fclose
extern fseek
extern ftell
extern pg_malloc
extern pg_strlen
extern pg_strcmp
extern pg_strcaseeq
extern pg_strspan_eq
extern pg_strdup
extern pg_strndup
extern pg_parse_u64
extern pg_zalloc
extern pg_free
extern pg_log
extern memcpy_fast

section .data
config_error:  dq 0                    ; char* describing last load error

section .rodata
s_pg_token:     db "PG_TOKEN", 0
s_pg_database:  db "PG_DATABASE", 0
s_pg_shard_count: db "PG_SHARD_COUNT", 0
s_pg_shard_ids: db "PG_SHARD_IDS", 0
s_pg_log_level: db "PG_LOG_LEVEL", 0
s_pg_config:    db "PG_CONFIG", 0
s_auto:         db "auto", 0
s_default_db:   db "./data/pg.sqlite", 0
s_default_rest: db "https://discord.com/api/v10", 0
s_default_gw:   db "wss://gateway.discord.gg", 0
file_pg_env:    db "./pg.env", 0
file_dot_env:   db "./.env", 0
mode_rb:        db "rb", 0

lvl_trace_s:    db "trace", 0
lvl_debug_s:    db "debug", 0
lvl_info_s:     db "info", 0
lvl_warn_s:     db "warn", 0
lvl_error_s:    db "error", 0

err_no_token:   db "PG_TOKEN is not set. Provide it via environment or config file.", 0
err_bad_token:  db "PG_TOKEN does not look like a bot token (expected 3 dot-separated parts).", 0
err_bad_shards: db "PG_SHARD_COUNT must be 'auto' or an integer between 1 and 256.", 0
err_bad_shard_ids: db "PG_SHARD_IDS must be a comma-separated list of integers below the shard count.", 0
err_bad_level:  db "PG_LOG_LEVEL must be trace, debug, info, warn, or error.", 0
err_bad_file:   db "config file too large", 0

section .text

; internal: (const char* path, pg_config* cfg) -> 1 if file read into cfg->tmp
; Reads file into a malloc'd buffer, parses KEY=VALUE lines, applies via
; cfg_apply_kv for known keys (only if not already set from a prior source;
; env is applied after files so it naturally wins).
config_read_file:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rbx, rdi                ; path
    mov     r12, rsi                ; cfg
    ; exists?
    test    rbx, rbx
    jz      .no
    mov     rdi, rbx
    mov     rsi, mode_rb
    call    fopen wrt ..plt
    test    rax, rax
    jz      .no
    mov     r13, rax                ; FILE*
    ; size: seek end
    mov     rdi, r13
    xor     esi, esi
    mov     edx, 2                  ; SEEK_END
    call    fseek wrt ..plt
    mov     rdi, r13
    call    ftell wrt ..plt
    mov     r14, rax                ; size
    cmp     r14, 1024*1024
    ja      .too_big
    mov     rdi, r13
    xor     esi, esi
    xor     edx, edx
    call    fseek wrt ..plt
    ; read
    lea     rdi, [r14 + 1]
    call    pg_malloc wrt ..plt
    mov     r15, rax
    mov     rdi, r15
    mov     esi, 1
    mov     rdx, r14
    mov     rcx, r13
    call    fread wrt ..plt
    mov     byte [r15 + r14], 0
    mov     rdi, r13
    call    fclose wrt ..plt
    ; parse lines
    mov     rdi, r15
    mov     rsi, r14
    mov     rdx, r12
    call    config_parse_buffer
    mov     rdi, r15
    call    pg_free wrt ..plt
    mov     eax, 1
    jmp     .out
.too_big:
    mov     rdi, r13
    call    fclose wrt ..plt
    lea     rax, [err_bad_file]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .out
.no:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: parse KEY=VALUE lines from buffer
; rdi = buf, rsi = len, rdx = cfg
config_parse_buffer:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; cursor
    mov     r12, rsi                ; end = buf+len
    add     r12, rbx
    mov     r13, rdx                ; cfg
    ; [rsp] = line start, [rsp+8] = key span, [rsp+16] = value span
.line:
    cmp     rbx, r12
    jae     .done
    mov     [rsp], rbx              ; line start
    ; find EOL
.line_scan:
    cmp     rbx, r12
    jae     .line_end
    movzx   eax, byte [rbx]
    cmp     al, 10
    je      .line_end
    cmp     al, 13
    je      .line_end
    inc     rbx
    jmp     .line_scan
.line_end:
    mov     r14, rbx                ; line end (exclusive)
    ; advance rbx past EOL chars
.dq:
    cmp     rbx, r12
    jae     .no_eol
    movzx   eax, byte [rbx]
    cmp     al, 10
    je      .adv_eol
    cmp     al, 13
    je      .adv_eol
    jmp     .no_eol
.adv_eol:
    inc     rbx
    jmp     .dq
.no_eol:
    ; trim line: skip leading ws, strip comments/inline ws
    mov     rdi, [rsp]
    mov     rsi, r14
    sub     rsi, rdi                ; line len
    ; skip leading spaces/tabs
    test    rsi, rsi
    jz      .line
.ltrim:
    movzx   eax, byte [rdi]
    cmp     al, ' '
    je      .lskip
    cmp     al, 9
    je      .lskip
    jmp     .ltrimmed
.lskip:
    inc     rdi
    dec     rsi
    test    rsi, rsi
    jz      .line
    jmp     .ltrim
.ltrimmed:
    movzx   eax, byte [rdi]
    cmp     al, '#'
    je      .line                   ; comment
    cmp     al, ';'
    je      .line
    ; find '=' within line
    mov     rcx, rdi
    xor     r15, r15                ; eq pos or 0
.find_eq:
    mov     rax, rcx
    sub     rax, rdi
    cmp     rax, rsi
    jae     .no_eq
    cmp     byte [rcx], '='
    je      .found_eq
    inc     rcx
    jmp     .find_eq
.found_eq:
    mov     r15, rcx
.no_eq:
    test    r15, r15
    jz      .line
    ; key = [rdi, r15), trim trailing ws
    mov     r8, r15
.key_rtrim:
    cmp     r8, rdi
    jbe     .key_done
    movzx   eax, byte [r8 - 1]
    cmp     al, ' '
    je      .key_dec
    cmp     al, 9
    je      .key_dec
    jmp     .key_done
.key_dec:
    dec     r8
    jmp     .key_rtrim
.key_done:
    ; value = (r15, lineend), trim both ends
    mov     r9, r15
    inc     r9                      ; past '='
    mov     r10, rdi
    add     r10, rsi                ; line end
.vtrim_l:
    cmp     r9, r10
    jae     .v_empty
    movzx   eax, byte [r9]
    cmp     al, ' '
    je      .vadv
    cmp     al, 9
    je      .vadv
    jmp     .vtrimmed
.vadv:
    inc     r9
    jmp     .vtrim_l
.vtrimmed:
.vtrim_r:
    cmp     r10, r9
    jbe     .v_done
    movzx   eax, byte [r10 - 1]
    cmp     al, ' '
    je      .vdec
    cmp     al, 9
    je      .vdec
    cmp     al, 13
    je      .vdec
    jmp     .v_done
.vdec:
    dec     r10
    jmp     .vtrim_r
.v_done:
    ; strip matching quotes
    mov     rax, r10
    sub     rax, r9
    cmp     rax, 2
    jb      .no_quotes
    movzx   eax, byte [r9]
    cmp     al, '"'
    jne     .no_quotes
    movzx   eax, byte [r10 - 1]
    cmp     al, '"'
    jne     .no_quotes
    inc     r9
    dec     r10
.no_quotes:
.v_empty:
    ; apply key/value: config_apply_kv(cfg, keyp, keyl, valp, vall)
    mov     rdi, r13                ; cfg
    mov     rsi, [rsp]              ; line start = key ptr
    mov     rdx, r8
    sub     rdx, rsi                ; key len
    mov     rcx, r9                 ; value ptr
    mov     r8, r10
    sub     r8, rcx                 ; value len
    call    config_apply_kv
    jmp     .line
.done:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: config_apply_kv(cfg, key_ptr, key_len, val_ptr, val_len)
config_apply_kv:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; cfg
    mov     r12, rsi                ; key ptr
    mov     r13, rdx                ; key len
    mov     r14, rcx                ; val ptr
    mov     r15, r8                 ; val len
    ; duplicate value
    mov     rdi, r14
    mov     rsi, r15
    call    pg_strndup wrt ..plt
    mov     [rsp], rax              ; owned value copy
    ; PG_TOKEN
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_pg_token]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .not_token
    cmp     qword [rbx + pg_config.token], 0
    jne     .out_free
    mov     rax, [rsp]
    mov     [rbx + pg_config.token], rax
    mov     [rbx + pg_config.token_len], r15
    jmp     .out
.not_token:
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_pg_database]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .not_db
    cmp     qword [rbx + pg_config.db_path], 0
    jne     .out_free
    mov     rax, [rsp]
    mov     [rbx + pg_config.db_path], rax
    jmp     .out
.not_db:
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_pg_shard_count]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .not_sc
    cmp     qword [rbx + pg_config.shard_count], 0
    jne     .out_free
    mov     rdi, [rsp]
    mov     rsi, r15
    mov     rdx, rbx
    add     rdx, pg_config.shard_count
    call    parse_shard_count_value
    jmp     .out
.not_sc:
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_pg_shard_ids]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .not_ids
    cmp     qword [rbx + pg_config.shard_ids], 0
    jne     .out_free
    mov     rax, [rsp]
    mov     [rbx + pg_config.shard_ids], rax
    jmp     .out                    ; ownership transferred
.not_ids:
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_pg_log_level]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .out_free
    cmp     qword [rbx + pg_config.log_level], 0
    jne     .out_free
    mov     rdi, [rsp]
    call    level_from_name
    mov     [rbx + pg_config.log_level], rax
    ; fall through to free
.out_free:
    mov     rdi, [rsp]
    call    pg_free wrt ..plt
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

parse_shard_count_value:
    push    rbp
    mov     rbp, rsp
    ; rdi = value str, rsi = len, rdx = out
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdx
    sub     rsp, 8
    mov     r12, rdi
    mov     r13, rsi
    ; "auto"?
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [s_auto]
    call    pg_strspan_eq wrt ..plt
    test    eax, eax
    jz      .numeric
    mov     qword [rbx], 0          ; auto
    jmp     .out
.numeric:
    mov     rdi, r12
    mov     rsi, r13
    mov     rdx, rbx
    call    pg_parse_u64 wrt ..plt
    test    eax, eax
    jz      .bad
    jmp     .out
.bad:
    mov     qword [rbx], 0
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; u64 level_from_name(const char* s) -> LOG_* (default LOG_INFO)
level_from_name:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rdi
    sub     rsp, 8
    mov     rdi, rbx
    lea     rsi, [lvl_trace_s]
    call    pg_strcaseeq wrt ..plt
    test    eax, eax
    jnz     .trace
    mov     rdi, rbx
    lea     rsi, [lvl_debug_s]
    call    pg_strcaseeq wrt ..plt
    test    eax, eax
    jnz     .debug
    mov     rdi, rbx
    lea     rsi, [lvl_warn_s]
    call    pg_strcaseeq wrt ..plt
    test    eax, eax
    jnz     .warn
    mov     rdi, rbx
    lea     rsi, [lvl_error_s]
    call    pg_strcaseeq wrt ..plt
    test    eax, eax
    jnz     .error
    mov     eax, LOG_INFO
    jmp     .out
.trace:
    xor     eax, eax
    jmp     .out
.debug:
    mov     eax, LOG_DEBUG
    jmp     .out
.warn:
    mov     eax, LOG_WARN
    jmp     .out
.error:
    mov     eax, LOG_ERROR
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; internal: apply env var (name in rdi as cstr) into cfg slot if env present
; generic: returns env value or 0
getenv_cstr:
    jmp     getenv wrt ..plt

; -----------------------------------------------------------------------------
; pg_config* pg_config_load(void)
; Returns a malloc'd config or NULL (config_error set, message logged).
; -----------------------------------------------------------------------------
global pg_config_load
pg_config_load:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 136                ; pg_config (80) + scratch
    mov     rbx, rsp                ; cfg (stack), copied to heap at end
    ; zero cfg
    mov     rdi, rbx
    mov     esi, pg_config_size
    ; zero inline
    xor     rax, rax
    mov     rcx, pg_config_size / 8
.zloop:
    mov     [rdi + rcx*8 - 8], rax
    dec     rcx
    jnz     .zloop
    mov     qword [rbx + pg_config.log_level], LOG_INFO
    mov     qword [config_error], 0
    ; ---- config file ----
    lea     rdi, [s_pg_config]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .try_pg_env
    mov     rdi, rax
    mov     rsi, rbx
    call    config_read_file
    jmp     .env_phase
.try_pg_env:
    mov     rdi, file_pg_env
    mov     rsi, rbx
    call    config_read_file
    test    eax, eax
    jnz     .env_phase
    mov     rdi, file_dot_env
    mov     rsi, rbx
    call    config_read_file
.env_phase:
    ; ---- environment overrides ----
    ; token
    lea     rdi, [s_pg_token]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .no_env_token
    ; replace file value
    mov     rdi, rax
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.token], rax
    mov     rdi, rax
    call    pg_strlen wrt ..plt
    mov     [rbx + pg_config.token_len], rax
.no_env_token:
    ; database
    lea     rdi, [s_pg_database]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .no_env_db
    mov     rdi, rax
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.db_path], rax
.no_env_db:
    ; shard count
    lea     rdi, [s_pg_shard_count]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .no_env_sc
    mov     r12, rax
    mov     rdi, r12
    lea     rsi, [s_auto]
    call    pg_strcaseeq wrt ..plt
    test    eax, eax
    jnz     .sc_auto
    mov     rdi, r12
    call    pg_strlen wrt ..plt
    mov     r13, rax
    mov     rdi, r12
    mov     rsi, r13
    lea     rdx, [rbp - 40]         ; scratch below saved regs? use stack slot
    lea     rdx, [rsp + 80]
    call    pg_parse_u64 wrt ..plt
    test    eax, eax
    jz      .bad_shards
    mov     rax, [rsp + 80]
    test    rax, rax
    jz      .bad_shards
    mov     [rbx + pg_config.shard_count], rax
    jmp     .no_env_sc
.sc_auto:
    mov     qword [rbx + pg_config.shard_count], 0
    jmp     .no_env_sc
.bad_shards:
    lea     rax, [err_bad_shards]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .fail
.no_env_sc:
    ; shard ids (string, parsed in validate)
    lea     rdi, [s_pg_shard_ids]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .no_env_ids
    mov     rdi, rax
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.shard_ids], rax
.no_env_ids:
    ; log level
    lea     rdi, [s_pg_log_level]
    call    getenv wrt ..plt
    test    rax, rax
    jz      .no_env_level
    mov     rdi, rax
    call    level_from_name
    mov     [rbx + pg_config.log_level], rax
.no_env_level:
    ; ---- defaults ----
    cmp     qword [rbx + pg_config.db_path], 0
    jne     .db_ok
    lea     rdi, [s_default_db]
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.db_path], rax
.db_ok:
    cmp     qword [rbx + pg_config.rest_base], 0
    jne     .rest_ok
    lea     rdi, [s_default_rest]
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.rest_base], rax
.rest_ok:
    cmp     qword [rbx + pg_config.gateway_url], 0
    jne     .gw_ok
    lea     rdi, [s_default_gw]
    call    pg_strdup wrt ..plt
    mov     [rbx + pg_config.gateway_url], rax
.gw_ok:
    ; ---- validation ----
    ; token present and plausibly shaped (two dots)
    cmp     qword [rbx + pg_config.token], 0
    je      .token_missing
    cmp     qword [rbx + pg_config.token_len], 20
    jb      .token_missing
    ; count dots
    mov     rdi, [rbx + pg_config.token]
    xor     r12, r12                ; dots
    xor     rcx, rcx
.dotloop:
    movzx   eax, byte [rdi + rcx]
    test    al, al
    jz      .dotdone
    cmp     al, '.'
    jne     .dotnext
    inc     r12
.dotnext:
    inc     rcx
    jmp     .dotloop
.dotdone:
    cmp     r12, 2
    je      .token_ok
.token_missing:
    cmp     qword [rbx + pg_config.token], 0
    jz      .token_absent
    lea     rax, [err_bad_token]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .fail
.token_absent:
    lea     rax, [err_no_token]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .fail
.token_ok:
    ; shard count range
    mov     rax, [rbx + pg_config.shard_count]
    cmp     rax, PG_SHARD_MAX
    jbe     .sc_ok
    lea     rax, [err_bad_shards]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .fail
.sc_ok:
    ; shard ids: parse CSV string into u64 array
    cmp     qword [rbx + pg_config.shard_ids], 0
    je      .ids_ok
    ; parse into array (max PG_SHARD_MAX entries)
    mov     rdi, [rbx + pg_config.shard_ids]
    call    parse_shard_id_list
    test    rax, rax
    jz      .bad_ids
    ; rax = count, rdx = array
    mov     [rbx + pg_config.shard_id_count], rax
    mov     rdi, [rbx + pg_config.shard_ids]
    mov     [rbx + pg_config.shard_ids], rdx
    call    pg_free wrt ..plt
    ; validate each id < count
    mov     r12, [rbx + pg_config.shard_id_count]
    test    r12, r12
    jz      .ids_ok
    mov     r13, [rbx + pg_config.shard_ids]
    xor     rcx, rcx
.idcheck:
    cmp     rcx, r12
    jae     .ids_ok
    mov     rax, [r13 + rcx*8]
    mov     rdx, [rbx + pg_config.shard_count]
    test    rdx, rdx
    jz      .idcheck_next            ; auto: defer
    cmp     rax, rdx
    jb      .idcheck_next
    jmp     .bad_ids
.idcheck_next:
    inc     rcx
    jmp     .idcheck
.bad_ids:
    lea     rax, [err_bad_shard_ids]
    mov     [config_error], rax
    xor     eax, eax
    jmp     .fail
.ids_ok:
    ; ---- copy to heap ----
    mov     rdi, pg_config_size
    call    pg_zalloc wrt ..plt
    mov     r14, rax
    mov     rdi, r14
    mov     rsi, rbx
    mov     rdx, pg_config_size
    call    memcpy_fast
    mov     rax, r14
    jmp     .out
.fail:
    ; free partially built cfg strings
    mov     rdi, [rbx + pg_config.token]
    test    rdi, rdi
    jz      .f1
    call    pg_free wrt ..plt
.f1:
    mov     rdi, [rbx + pg_config.db_path]
    test    rdi, rdi
    jz      .f2
    call    pg_free wrt ..plt
.f2:
    mov     rdi, [rbx + pg_config.rest_base]
    test    rdi, rdi
    jz      .f3
    call    pg_free wrt ..plt
.f3:
    mov     rdi, [rbx + pg_config.gateway_url]
    test    rdi, rdi
    jz      .f4
    call    pg_free wrt ..plt
.f4:
    mov     rdi, [rbx + pg_config.shard_ids]
    test    rdi, rdi
    jz      .f5
    call    pg_free wrt ..plt
.f5:
    xor     eax, eax
.out:
    add     rsp, 136
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; internal: parse "0,1,5" -> count in rax, malloc'd u64 array in rdx
parse_shard_id_list:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi                ; str
    mov     rdi, PG_SHARD_MAX * 8
    call    pg_zalloc wrt ..plt
    mov     r12, rax                ; array
    xor     r13, r13                ; count
    xor     r14, r14                ; cursor
.parse:
    ; skip ws
.skip:
    movzx   eax, byte [rbx + r14]
    cmp     al, ' '
    je      .skipadv
    cmp     al, 9
    je      .skipadv
    jmp     .skipped
.skipadv:
    inc     r14
    jmp     .skip
.skipped:
    movzx   eax, byte [rbx + r14]
    test    al, al
    jz      .done
    ; number span
    mov     r15, r14
.num:
    movzx   eax, byte [rbx + r15]
    cmp     al, '0'
    jb      .numend
    cmp     al, '9'
    ja      .numend
    inc     r15
    jmp     .num
.numend:
    cmp     r15, r14
    je      .bad                    ; no digits
    ; parse
    mov     qword [rsp], 0
    lea     rdi, [rbx + r14]
    mov     rsi, r15
    sub     rsi, r14
    lea     rdx, [rsp]
    call    pg_parse_u64 wrt ..plt
    test    eax, eax
    jz      .bad
    cmp     r13, PG_SHARD_MAX
    jae     .bad
    mov     rax, [rsp]
    mov     [r12 + r13*8], rax
    inc     r13
    mov     r14, r15
    ; skip ws then optional comma
.skip2:
    movzx   eax, byte [rbx + r14]
    cmp     al, ' '
    je      .skip2adv
    cmp     al, 9
    je      .skip2adv
    jmp     .skipped2
.skip2adv:
    inc     r14
    jmp     .skip2
.skipped2:
    movzx   eax, byte [rbx + r14]
    test    al, al
    jz      .done
    cmp     al, ','
    jne     .bad
    inc     r14
    jmp     .parse
.done:
    mov     rax, r13
    mov     rdx, r12
    jmp     .out
.bad:
    mov     rdi, r12
    call    pg_free wrt ..plt
    xor     eax, eax
    xor     edx, edx
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; const char* pg_config_last_error(void)
global pg_config_last_error
pg_config_last_error:
    mov     rax, [config_error]
    ret

; void pg_config_free(pg_config* cfg)
global pg_config_free
pg_config_free:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     rbx, rdi
    sub     rsp, 8
    test    rbx, rbx
    jz      .out
    mov     rdi, [rbx + pg_config.token]
    test    rdi, rdi
    jz      .f1
    call    pg_free wrt ..plt
.f1:
    mov     rdi, [rbx + pg_config.db_path]
    test    rdi, rdi
    jz      .f2
    call    pg_free wrt ..plt
.f2:
    mov     rdi, [rbx + pg_config.rest_base]
    test    rdi, rdi
    jz      .f3
    call    pg_free wrt ..plt
.f3:
    mov     rdi, [rbx + pg_config.gateway_url]
    test    rdi, rdi
    jz      .f4
    call    pg_free wrt ..plt
.f4:
    mov     rdi, [rbx + pg_config.shard_ids]
    test    rdi, rdi
    jz      .f5
    call    pg_free wrt ..plt
.f5:
    mov     rdi, rbx
    call    pg_free wrt ..plt
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
