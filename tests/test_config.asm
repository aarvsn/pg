; -----------------------------------------------------------------------------
; test_config.asm — configuration loading tests.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern pg_config_load
extern pg_config_free
extern pg_config_last_error
extern pg_strcmp
extern setenv
extern unsetenv
extern unlink
extern exit

section .data
g_token: dq 0
g_text:  dq 0
g_voice: dq 0
g_msg:   dq 0
g_vol:   dq 0
g_loop:  dq 0
g_shuf:  dq 0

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
    sub     rsp, 8

    ; ---- case 1: no token -> must fail with clear error ----
    lea     rdi, [env_token]
    call    unsetenv wrt ..plt
    call    pg_config_load
    CHECK_FALSE rax, "config without token fails"
    call    pg_config_last_error
    CHECK_TRUE rax, "error message set"

    ; ---- case 2: token via env ----
    lea     rdi, [env_token]
    lea     rsi, [token_value]
    mov     edx, 1                  ; overwrite
    call    setenv wrt ..plt
    ; clear others
    lea     rdi, [env_db]
    call    unsetenv wrt ..plt
    lea     rdi, [env_shards]
    call    unsetenv wrt ..plt
    lea     rdi, [env_shardids]
    call    unsetenv wrt ..plt
    lea     rdi, [env_level]
    call    unsetenv wrt ..plt
    lea     rdi, [env_cfgfile]
    call    unsetenv wrt ..plt
    call    pg_config_load
    CHECK_TRUE rax, "config with env token loads"
    mov     rbx, rax
    ; defaults applied
    mov     rax, [rbx + pg_config.db_path]
    CHECK_TRUE rax, "default db path"
    mov     rax, [rbx + pg_config.log_level]
    CHECK_U64 rax, LOG_INFO, "default log level"
    mov     rax, [rbx + pg_config.shard_count]
    CHECK_U64 rax, 0, "default shard count auto"
    mov     rdi, rbx
    call    pg_config_free

    ; ---- case 3: bad token shape ----
    lea     rdi, [env_token]
    lea     rsi, [bad_token]
    mov     edx, 1
    call    setenv wrt ..plt
    call    pg_config_load
    CHECK_FALSE rax, "malformed token rejected"
    lea     rdi, [env_token]
    lea     rsi, [token_value]
    mov     edx, 1
    call    setenv wrt ..plt

    ; ---- case 4: shard count validation ----
    lea     rdi, [env_shards]
    lea     rsi, [shards_bad]
    mov     edx, 1
    call    setenv wrt ..plt
    call    pg_config_load
    CHECK_FALSE rax, "shard count 999 rejected"
    lea     rdi, [env_shards]
    lea     rsi, [shards_ok]
    mov     edx, 1
    call    setenv wrt ..plt
    call    pg_config_load
    CHECK_TRUE rax, "shard count 4 ok"
    mov     rbx, rax
    mov     rax, [rbx + pg_config.shard_count]
    CHECK_U64 rax, 4, "shard count value"
    mov     rdi, rbx
    call    pg_config_free
    lea     rdi, [env_shards]
    call    unsetenv wrt ..plt

    ; ---- case 5: shard ids parse ----
    lea     rdi, [env_shardids]
    lea     rsi, [shardids_val]
    mov     edx, 1
    call    setenv wrt ..plt
    call    pg_config_load
    CHECK_TRUE rax, "shard ids load"
    mov     rbx, rax
    mov     rax, [rbx + pg_config.shard_id_count]
    CHECK_U64 rax, 3, "shard id count"
    mov     rax, [rbx + pg_config.shard_ids]
    mov     rcx, [rax + 16]         ; third id
    CHECK_U64 rcx, 7, "shard id[2]"
    mov     rdi, rbx
    call    pg_config_free
    lea     rdi, [env_shardids]
    call    unsetenv wrt ..plt

    ; ---- case 6: config file with env override ----
    lea     rdi, [env_cfgfile]
    lea     rsi, [cfg_path]
    mov     edx, 1
    call    setenv wrt ..plt
    ; write test file
    call    write_cfg_file
    call    pg_config_load
    CHECK_TRUE rax, "config file loads"
    mov     rbx, rax
    mov     rax, [rbx + pg_config.db_path]
    mov     rdi, rax
    mov     rsi, file_db_path
    call    pg_strcmp
    test    eax, eax
    jz      .ok_db
    mov     rdi, m_dbpath
    call    test_fail
.ok_db:
    ; env token should still be present (env wins over file's missing token)
    mov     rax, [rbx + pg_config.token]
    CHECK_TRUE rax, "env token kept with file"
    mov     rdi, rbx
    call    pg_config_free
    ; cleanup file
    lea     rdi, [cfg_path]
    call    unlink wrt ..plt
    lea     rdi, [env_cfgfile]
    call    unsetenv wrt ..plt
    lea     rdi, [env_token]
    call    unsetenv wrt ..plt

    ; ---- done ----
    mov     rdi, ok_msg
    mov     rax, 1
    mov     rsi, rdi
    mov     edi, 1
    mov     rdx, ok_len
    syscall
    xor     eax, eax
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; write a small config file for case 6
write_cfg_file:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    lea     rdi, [cfg_path]
    mov     [rsp], rdi
    mov     rax, 2                  ; SYS_open
    mov     rsi, 0x241              ; O_WRONLY|O_CREAT|O_TRUNC
    mov     edx, 0x1A4              ; 0644
    syscall
    mov     rdi, rax
    mov     [rsp + 8], rdi
    lea     rsi, [cfg_content]
    mov     rdx, cfg_content_len
    mov     rax, 1                  ; SYS_write
    syscall
    mov     rdi, [rsp + 8]
    mov     rax, 3                  ; SYS_close
    syscall
    add     rsp, 16
    pop     rbp
    ret

section .rodata
env_token:    db "PG_TOKEN", 0
env_db:       db "PG_DATABASE", 0
env_shards:   db "PG_SHARD_COUNT", 0
env_shardids: db "PG_SHARD_IDS", 0
env_level:    db "PG_LOG_LEVEL", 0
env_cfgfile:  db "PG_CONFIG", 0
token_value:  db "MTE0NjY2NjY2NjY2NjY2NjY2NjY2.GxYzZz.fakefakefakefakefakefake", 0
bad_token:    db "shorttoken", 0
shards_bad:   db "999", 0
shards_ok:    db "4", 0
shardids_val: db "0,3,7", 0
cfg_path:     db "/tmp/pg_test_config.env", 0
file_db_path: db "/tmp/pg_test.sqlite", 0
m_dbpath:     db "db path from file", 0
cfg_content:  db "# test config", 10
              db "PG_DATABASE = /tmp/pg_test.sqlite", 10
              db "PG_LOG_LEVEL=debug", 10
cfg_content_len: equ $ - cfg_content
ok_msg:       db "test_config: all checks passed", 10
ok_len:       equ $ - ok_msg
