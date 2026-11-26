; -----------------------------------------------------------------------------
; migrations.asm — schema versioning.  Each migration runs in its own
; transaction; meta.schema_version tracks progress for crash recovery.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern db_exec
extern db_prepare
extern db_step
extern db_finalize
extern db_bind_i64
extern db_column_i64
extern db_column_text
extern db_reset
extern pg_log

section .rodata
align 8
; Migration list, terminated by 0.  Index+1 == version.
migrations:
    dq mig_v1, mig_v2, mig_v3, 0

mig_v1: db "CREATE TABLE IF NOT EXISTS meta (", 10
        db "  key TEXT PRIMARY KEY,", 10
        db "  value TEXT NOT NULL", 10
        db ");", 10
        db "CREATE TABLE IF NOT EXISTS guild_config (", 10
        db "  guild_id INTEGER PRIMARY KEY,", 10
        db "  text_channel_id INTEGER NOT NULL,", 10
        db "  voice_channel_id INTEGER NOT NULL,", 10
        db "  player_message_id INTEGER NOT NULL DEFAULT 0,", 10
        db "  configured_at INTEGER NOT NULL,", 10
        db "  updated_at INTEGER NOT NULL", 10
        db ");", 0

mig_v2: db "CREATE TABLE IF NOT EXISTS guild_prefs (", 10
        db "  guild_id INTEGER PRIMARY KEY REFERENCES guild_config(guild_id) ON DELETE CASCADE,", 10
        db "  volume INTEGER NOT NULL DEFAULT 100,", 10
        db "  loop_mode INTEGER NOT NULL DEFAULT 0,", 10
        db "  shuffle INTEGER NOT NULL DEFAULT 0,", 10
        db "  updated_at INTEGER NOT NULL", 10
        db ");", 0

mig_v3: db "CREATE TABLE IF NOT EXISTS user_prefs (", 10
        db "  user_id INTEGER PRIMARY KEY,", 10
        db "  volume INTEGER NOT NULL DEFAULT 100,", 10
        db "  updated_at INTEGER NOT NULL", 10
        db ");", 0

sql_get_version: db "SELECT value FROM meta WHERE key='schema_version';", 0
sql_set_version: db "INSERT INTO meta(key,value) VALUES('schema_version',?1) ", 10
                 db "ON CONFLICT(key) DO UPDATE SET value=excluded.value;", 0
sql_begin:       db "BEGIN IMMEDIATE;", 0
sql_commit:      db "COMMIT;", 0
sql_rollback:    db "ROLLBACK;", 0

m_mod:      db "migrations", 0
fmt_mig:    db "applying schema migration v%d", 0
fmt_badcur: db "current schema version %d is newer than binary supports", 0
fmt_done:   db "schema at version %d", 0

section .text

; i32 db_migrate(sqlite3* db) — 0 on success
global db_migrate
db_migrate:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 40
    mov     rbx, rdi                ; db
    mov     r12, 0                  ; current version
    ; ensure meta table exists (idempotent)
    mov     rdi, rbx
    lea     rsi, [mig_v1]           ; contains meta DDL first
    call    db_exec
    test    eax, eax
    jnz     .fail
    ; read current version
    mov     rdi, rbx
    lea     rsi, [sql_get_version]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     r13, rax                ; stmt
    mov     rdi, r13
    call    db_step
    cmp     eax, 100                ; SQLITE_ROW
    jne     .no_version
    mov     rdi, r13
    xor     esi, esi
    call    db_column_text
    test    rax, rax
    jz      .no_version
    ; parse decimal
    xor     r12, r12
    xor     rcx, rcx
.pv:
    movzx   edx, byte [rax + rcx]
    test    dl, dl
    jz      .pv_done
    cmp     dl, '0'
    jb      .pv_done
    cmp     dl, '9'
    ja      .pv_done
    imul    r12, r12, 10
    sub     edx, '0'
    add     r12, rdx
    inc     rcx
    jmp     .pv
.pv_done:
.no_version:
    mov     rdi, r13
    call    db_finalize
    ; too new?
    cmp     r12, 3
    jbe     .version_ok
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [fmt_badcur]
    mov     rcx, r12
    call    pg_log
    mov     eax, -1
    jmp     .out
.version_ok:
    ; apply pending migrations: entry version = (cursor - table)/8 + 1
    lea     r13, [migrations]       ; table cursor
.apply_loop:
    mov     r14, [r13]
    test    r14, r14
    jz      .done
    mov     r15, r13
    lea     rax, [migrations]
    sub     r15, rax                ; byte offset
    shr     r15, 3                  ; entry index
    inc     r15                     ; entry version
    cmp     r15, r12
    jbe     .next                   ; already applied
    ; log
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [fmt_mig]
    mov     rcx, r15
    call    pg_log
    ; BEGIN; apply; set version; COMMIT  (rollback on error)
    mov     rdi, rbx
    lea     rsi, [sql_begin]
    call    db_exec
    test    eax, eax
    jnz     .fail
    mov     rdi, rbx
    mov     rsi, r14
    call    db_exec
    test    eax, eax
    jnz     .rollback
    ; set version
    mov     rdi, rbx
    lea     rsi, [sql_set_version]
    call    db_prepare
    test    rax, rax
    jz      .rollback
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r15
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101                ; DONE
    jne     .rollback
    mov     rdi, [rsp]
    call    db_finalize
    mov     rdi, rbx
    lea     rsi, [sql_commit]
    call    db_exec
    test    eax, eax
    jnz     .fail
    mov     r12, r15
.next:
    add     r13, 8
    jmp     .apply_loop
.done:
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [fmt_done]
    mov     rcx, r12
    call    pg_log
    xor     eax, eax
    jmp     .out
.rollback:
    mov     rdi, rbx
    lea     rsi, [sql_rollback]
    call    db_exec
    mov     eax, -1
    jmp     .out
.fail:
    mov     eax, -1
.out:
    add     rsp, 40
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; ---------------------------------------------------------------------------
; Guild config persistence helpers (used by commands + startup)
; ---------------------------------------------------------------------------

section .rodata
sql_upsert_guild: db "INSERT INTO guild_config(guild_id,text_channel_id,voice_channel_id,player_message_id,configured_at,updated_at) ", 10
                  db "VALUES(?1,?2,?3,?4,strftime('%s','now'),strftime('%s','now')) ", 10
                  db "ON CONFLICT(guild_id) DO UPDATE SET ", 10
                  db "  text_channel_id=excluded.text_channel_id,", 10
                  db "  voice_channel_id=excluded.voice_channel_id,", 10
                  db "  player_message_id=excluded.player_message_id,", 10
                  db "  updated_at=excluded.updated_at;", 0
sql_set_msg_id:   db "UPDATE guild_config SET player_message_id=?2, updated_at=strftime('%s','now') WHERE guild_id=?1;", 0
sql_get_guild:    db "SELECT text_channel_id,voice_channel_id,player_message_id FROM guild_config WHERE guild_id=?1;", 0
sql_get_prefs:    db "SELECT volume,loop_mode,shuffle FROM guild_prefs WHERE guild_id=?1;", 0
sql_upsert_prefs: db "INSERT INTO guild_prefs(guild_id,volume,loop_mode,shuffle,updated_at) ", 10
                  db "VALUES(?1,?2,?3,?4,strftime('%s','now')) ", 10
                  db "ON CONFLICT(guild_id) DO UPDATE SET volume=excluded.volume,", 10
                  db "  loop_mode=excluded.loop_mode,shuffle=excluded.shuffle,updated_at=excluded.updated_at;", 0
sql_del_guild:    db "DELETE FROM guild_config WHERE guild_id=?1;", 0
sql_upsert_user:  db "INSERT INTO user_prefs(user_id,volume,updated_at) VALUES(?1,?2,strftime('%s','now')) ", 10
                  db "ON CONFLICT(user_id) DO UPDATE SET volume=excluded.volume,updated_at=excluded.updated_at;", 0

section .text

; i32 db_save_guild_config(sqlite3* db, u64 guild, u64 text_ch, u64 voice_ch, u64 msg_id)
global db_save_guild_config
db_save_guild_config:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     r15, r8
    mov     rdi, rbx
    lea     rsi, [sql_upsert_guild]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 2
    mov     rdx, r13
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 3
    mov     rdx, r14
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 4
    mov     rdx, r15
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101
    jne     .fail_fin
    mov     rdi, [rsp]
    call    db_finalize
    xor     eax, eax
    jmp     .out
.fail_fin:
    mov     rdi, [rsp]
    call    db_finalize
.fail:
    mov     eax, -1
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_set_player_message(sqlite3* db, u64 guild, u64 msg_id)
global db_set_player_message
db_set_player_message:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     rdi, rbx
    lea     rsi, [sql_set_msg_id]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 2
    mov     rdx, r13
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101
    jne     .fail_fin
    mov     rdi, [rsp]
    call    db_finalize
    xor     eax, eax
    jmp     .out
.fail_fin:
    mov     rdi, [rsp]
    call    db_finalize
.fail:
    mov     eax, -1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_get_guild_config(sqlite3* db, u64 guild, u64* text_ch, u64* voice_ch, u64* msg_id)
; returns 1 if a row exists, 0 if not, -1 on error
global db_get_guild_config
db_get_guild_config:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     [rsp], r8               ; msg_id out
    mov     rdi, rbx
    lea     rsi, [sql_get_guild]
    call    db_prepare
    test    rax, rax
    jz      .error
    mov     rbx, rax
    mov     rdi, rbx
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, rbx
    call    db_step
    cmp     eax, 100
    jne     .no_row
    mov     rdi, rbx
    xor     esi, esi
    call    db_column_i64
    mov     [r13], rax
    mov     rdi, rbx
    mov     esi, 1
    call    db_column_i64
    mov     [r14], rax
    mov     rdi, rbx
    mov     esi, 2
    call    db_column_i64
    mov     rcx, [rsp]
    mov     [rcx], rax
    mov     rdi, rbx
    call    db_finalize
    mov     eax, 1
    jmp     .out
.no_row:
    mov     rdi, rbx
    call    db_finalize
    xor     eax, eax
    jmp     .out
.error:
    mov     eax, -1
.out:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_get_guild_prefs(sqlite3* db, u64 guild, u64* volume, u64* loop, u64* shuffle)
; 1 row, 0 none, -1 error
global db_get_guild_prefs
db_get_guild_prefs:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     [rsp], r8
    mov     rdi, rbx
    lea     rsi, [sql_get_prefs]
    call    db_prepare
    test    rax, rax
    jz      .error
    mov     rbx, rax
    mov     rdi, rbx
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, rbx
    call    db_step
    cmp     eax, 100
    jne     .no_row
    mov     rdi, rbx
    xor     esi, esi
    call    db_column_i64
    mov     [r13], rax
    mov     rdi, rbx
    mov     esi, 1
    call    db_column_i64
    mov     [r14], rax
    mov     rdi, rbx
    mov     esi, 2
    call    db_column_i64
    mov     rcx, [rsp]
    mov     [rcx], rax
    mov     rdi, rbx
    call    db_finalize
    mov     eax, 1
    jmp     .out
.no_row:
    mov     rdi, rbx
    call    db_finalize
    xor     eax, eax
    jmp     .out
.error:
    mov     eax, -1
.out:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_save_guild_prefs(sqlite3* db, u64 guild, u64 volume, u64 loop, u64 shuffle)
global db_save_guild_prefs
db_save_guild_prefs:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     r14, rcx
    mov     r15, r8
    mov     rdi, rbx
    lea     rsi, [sql_upsert_prefs]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 2
    mov     rdx, r13
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 3
    mov     rdx, r14
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 4
    mov     rdx, r15
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101
    jne     .fail_fin
    mov     rdi, [rsp]
    call    db_finalize
    xor     eax, eax
    jmp     .out
.fail_fin:
    mov     rdi, [rsp]
    call    db_finalize
.fail:
    mov     eax, -1
.out:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_delete_guild(sqlite3* db, u64 guild)
global db_delete_guild
db_delete_guild:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    mov     rbx, rdi
    mov     r12, rsi
    mov     rdi, rbx
    lea     rsi, [sql_del_guild]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101
    jne     .fail_fin
    mov     rdi, [rsp]
    call    db_finalize
    xor     eax, eax
    jmp     .out
.fail_fin:
    mov     rdi, [rsp]
    call    db_finalize
.fail:
    mov     eax, -1
.out:
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_save_user_volume(sqlite3* db, u64 user, u64 volume)
global db_save_user_volume
db_save_user_volume:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    mov     rdi, rbx
    lea     rsi, [sql_upsert_user]
    call    db_prepare
    test    rax, rax
    jz      .fail
    mov     [rsp], rax
    mov     rdi, rax
    mov     esi, 1
    mov     rdx, r12
    call    db_bind_i64
    mov     rdi, [rsp]
    mov     esi, 2
    mov     rdx, r13
    call    db_bind_i64
    mov     rdi, [rsp]
    call    db_step
    cmp     eax, 101
    jne     .fail_fin
    mov     rdi, [rsp]
    call    db_finalize
    xor     eax, eax
    jmp     .out
.fail_fin:
    mov     rdi, [rsp]
    call    db_finalize
.fail:
    mov     eax, -1
.out:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
