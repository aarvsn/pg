; -----------------------------------------------------------------------------
; test_sqlite.asm — database open/migrate/CRUD/rollback tests.
; -----------------------------------------------------------------------------
%include "pg.inc"
%include "test.inc"

default rel

extern db_open
extern db_close
extern db_exec
extern db_prepare
extern db_step
extern db_finalize
extern db_bind_i64
extern db_bind_text
extern db_column_i64
extern db_column_text
extern db_migrate
extern db_save_guild_config
extern db_get_guild_config
extern db_set_player_message
extern db_save_guild_prefs
extern db_get_guild_prefs
extern db_delete_guild
extern db_save_user_volume
extern unlink
extern exit

section .data
g_text:  dq 0
g_voice: dq 0
g_msg:   dq 0
g_vol:   dq 0
g_loop:  dq 0
g_shuf:  dq 0

GUILD_ID equ 123456789012345678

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

    ; clean previous runs
    lea     rdi, [db_file]
    call    unlink wrt ..plt
    lea     rdi, [db_wal]
    call    unlink wrt ..plt
    lea     rdi, [db_shm]
    call    unlink wrt ..plt

    ; ---- open + migrate ----
    lea     rdi, [db_file]
    call    db_open
    CHECK_TRUE rax, "db open"
    mov     rbx, rax
    mov     rdi, rbx
    call    db_migrate
    test    eax, eax
    jz      .mig_ok
    mov     rdi, m_mig
    call    test_fail
.mig_ok:
    ; re-run migrate: idempotent
    mov     rdi, rbx
    call    db_migrate
    test    eax, eax
    jz      .mig2_ok
    mov     rdi, m_mig2
    call    test_fail
.mig2_ok:

    ; ---- save + load guild config ----
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    mov     rdx, 111111111111111111
    mov     rcx, 222222222222222222
    xor     r8d, r8d                ; msg id 0
    call    db_save_guild_config
    test    eax, eax
    jz      .save_ok
    mov     rdi, m_save
    call    test_fail
.save_ok:
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    lea     rdx, [g_text]
    lea     rcx, [g_voice]
    lea     r8, [g_msg]
    call    db_get_guild_config
    CHECK_U64 rax, 1, "guild config row found"
    mov     rax, [g_text]
    mov     rcx, 111111111111111111
    cmp     rax, rcx
    je      .t_ok
    mov     rdi, m_text
    call    test_fail
.t_ok:
    mov     rax, [g_voice]
    mov     rcx, 222222222222222222
    cmp     rax, rcx
    je      .v_ok
    mov     rdi, m_voice
    call    test_fail
.v_ok:

    ; ---- set player message ----
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    mov     rdx, 999999999999999999
    call    db_set_player_message
    test    eax, eax
    jz      .msg_ok
    mov     rdi, m_msg
    call    test_fail
.msg_ok:
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    lea     rdx, [g_text]
    lea     rcx, [g_voice]
    lea     r8, [g_msg]
    call    db_get_guild_config
    mov     rax, [g_msg]
    mov     rcx, 999999999999999999
    cmp     rax, rcx
    je      .msgv_ok
    mov     rdi, m_msgv
    call    test_fail
.msgv_ok:

    ; ---- prefs ----
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    mov     edx, 85
    mov     ecx, 2                  ; loop one
    mov     r8d, 1                  ; shuffle
    call    db_save_guild_prefs
    test    eax, eax
    jz      .prefs_ok
    mov     rdi, m_prefs
    call    test_fail
.prefs_ok:
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    lea     rdx, [g_vol]
    lea     rcx, [g_loop]
    lea     r8, [g_shuf]
    call    db_get_guild_prefs
    CHECK_U64 rax, 1, "prefs row"
    mov     rax, [g_vol]
    CHECK_U64 rax, 85, "volume"
    mov     rax, [g_loop]
    CHECK_U64 rax, 2, "loop mode"
    mov     rax, [g_shuf]
    CHECK_U64 rax, 1, "shuffle"

    ; ---- user prefs ----
    mov     rdi, rbx
    mov     esi, 987654321
    mov     edx, 60
    call    db_save_user_volume
    test    eax, eax
    jz      .user_ok
    mov     rdi, m_user
    call    test_fail
.user_ok:

    ; ---- transaction rollback via raw exec ----
    mov     rdi, rbx
    lea     rsi, [sql_begin]
    call    db_exec
    test    eax, eax
    jnz     .tx_fail
    mov     rdi, rbx
    lea     rsi, [sql_insert_tmp]
    call    db_exec
    test    eax, eax
    jnz     .tx_fail
    mov     rdi, rbx
    lea     rsi, [sql_rollback]
    call    db_exec
    test    eax, eax
    jnz     .tx_fail
    ; row must not exist
    mov     rdi, rbx
    lea     rsi, [sql_count_tmp]
    call    db_prepare
    CHECK_TRUE rax, "count stmt"
    mov     r12, rax
    mov     rdi, r12
    call    db_step
    cmp     eax, 100
    jne     .tx_fail
    mov     rdi, r12
    xor     esi, esi
    call    db_column_i64
    CHECK_U64 rax, 0, "rollback removed row"
    mov     rdi, r12
    call    db_finalize
    jmp     .tx_ok
.tx_fail:
    mov     rdi, m_tx
    call    test_fail
.tx_ok:

    ; ---- parameterized text binding (injection safety smoke test) ----
    mov     rdi, rbx
    lea     rsi, [sql_bindtest]
    call    db_prepare
    CHECK_TRUE rax, "bindtest stmt"
    mov     r12, rax
    mov     rdi, r12
    mov     esi, 1
    lea     rdx, [injection_str]
    call    db_bind_text
    mov     rdi, r12
    call    db_step
    cmp     eax, 101
    je      .bind_ok
    mov     rdi, m_bind
    call    test_fail
.bind_ok:
    mov     rdi, r12
    call    db_finalize
    ; read it back: the payload string must match exactly as a key
    mov     rdi, rbx
    lea     rsi, [sql_bindread]
    call    db_prepare
    CHECK_TRUE rax, "bindread stmt"
    mov     r12, rax
    mov     rdi, r12
    mov     esi, 1
    lea     rdx, [injection_str]
    call    db_bind_text
    mov     rdi, r12
    call    db_step
    cmp     eax, 100
    jne     .bind_read_fail
    mov     rdi, r12
    xor     esi, esi
    call    db_column_text
    mov     rdi, rax
    lea     rsi, [expected_42]
    ; strcmp
    call    local_strcmp
    test    eax, eax
    jz      .bind_read_ok
.bind_read_fail:
    mov     rdi, m_bindread
    call    test_fail
.bind_read_ok:
    mov     rdi, r12
    call    db_finalize

    ; ---- close/reopen persistence ----
    mov     rdi, rbx
    call    db_close
    lea     rdi, [db_file]
    call    db_open
    CHECK_TRUE rax, "reopen"
    mov     rbx, rax
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    lea     rdx, [g_text]
    lea     rcx, [g_voice]
    lea     r8, [g_msg]
    call    db_get_guild_config
    CHECK_U64 rax, 1, "config persists across restart"
    mov     rax, [g_msg]
    mov     rcx, 999999999999999999
    cmp     rax, rcx
    je      .persist_ok
    mov     rdi, m_persist
    call    test_fail
.persist_ok:

    ; ---- delete guild (cascade prefs) ----
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    call    db_delete_guild
    test    eax, eax
    jz      .del_ok
    mov     rdi, m_del
    call    test_fail
.del_ok:
    mov     rdi, rbx
    mov     rsi, GUILD_ID
    lea     rdx, [g_text]
    lea     rcx, [g_voice]
    lea     r8, [g_msg]
    call    db_get_guild_config
    CHECK_U64 rax, 0, "deleted guild gone"

    mov     rdi, rbx
    call    db_close

    ; cleanup
    lea     rdi, [db_file]
    call    unlink wrt ..plt
    lea     rdi, [db_wal]
    call    unlink wrt ..plt
    lea     rdi, [db_shm]
    call    unlink wrt ..plt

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

local_strcmp:
.loop:
    movzx   eax, byte [rdi]
    movzx   ecx, byte [rsi]
    cmp     al, cl
    jne     .diff
    test    al, al
    jz      .eq
    inc     rdi
    inc     rsi
    jmp     .loop
.eq:
    xor     eax, eax
    ret
.diff:
    sub     eax, ecx
    ret

section .rodata
db_file:     db "/tmp/pg_test_db.sqlite", 0
db_wal:      db "/tmp/pg_test_db.sqlite-wal", 0
db_shm:      db "/tmp/pg_test_db.sqlite-shm", 0
m_mig:       db "migrate", 0
m_mig2:      db "migrate idempotent", 0
m_save:      db "save guild config", 0
m_text:      db "text channel roundtrip", 0
m_voice:     db "voice channel roundtrip", 0
m_msg:       db "set player message", 0
m_msgv:      db "player message value", 0
m_prefs:     db "save prefs", 0
m_user:      db "user prefs", 0
m_tx:        db "transaction rollback", 0
m_bind:      db "bind injection", 0
m_bindread:  db "bind roundtrip", 0
m_persist:   db "persistence", 0
m_del:       db "delete guild", 0
sql_begin:   db "BEGIN IMMEDIATE;", 0
sql_rollback: db "ROLLBACK;", 0
sql_insert_tmp: db "INSERT INTO user_prefs(user_id,volume,updated_at) VALUES(1,1,1);", 0
sql_count_tmp: db "SELECT COUNT(*) FROM user_prefs WHERE user_id=1;", 0
sql_bindtest: db "INSERT INTO meta(key,value) VALUES(?1,'42');", 0
sql_bindread: db "SELECT value FROM meta WHERE key=?1;", 0
injection_str: db "bob'); DROP TABLE user_prefs;--", 0
expected_42:  db "42", 0
ok_msg:      db "test_sqlite: all checks passed", 10
ok_len:      equ $ - ok_msg
