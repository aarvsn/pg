; -----------------------------------------------------------------------------
; sqlite.asm — SQLite3 wrapper via the C ABI (parameterized statements only).
; Opening mode includes FULLMUTEX so the handle is safe across threads.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern sqlite3_open_v2
extern sqlite3_close_v2
extern sqlite3_exec
extern sqlite3_prepare_v2
extern sqlite3_bind_int64
extern sqlite3_bind_text
extern sqlite3_bind_null
extern sqlite3_step
extern sqlite3_reset
extern sqlite3_column_int64
extern sqlite3_column_text
extern sqlite3_finalize
extern sqlite3_last_insert_rowid
extern sqlite3_changes
extern sqlite3_errmsg
extern sqlite3_free

%define SQLITE_OPEN_READWRITE   0x00000002
%define SQLITE_OPEN_CREATE      0x00000004
%define SQLITE_OPEN_FULLMUTEX   0x00010000

%define SQLITE_OK               0
%define SQLITE_ROW              100
%define SQLITE_DONE             101

section .text

; sqlite3* db_open(const char* path)
global db_open
db_open:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi                ; path
    mov     qword [rsp], 0
    mov     rdi, rbx                ; filename
    lea     rsi, [rsp]              ; &out db handle
    mov     edx, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    xor     ecx, ecx                ; zVfs: default
    call    sqlite3_open_v2 wrt ..plt
    test    eax, eax
    jnz     .fail
    mov     rbx, [rsp]              ; db
    mov     rdi, rbx
    lea     rsi, [pragma_wal]
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    sqlite3_exec wrt ..plt
    mov     rdi, rbx
    lea     rsi, [pragma_busy]
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    sqlite3_exec wrt ..plt
    mov     rdi, rbx
    lea     rsi, [pragma_fk]
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    sqlite3_exec wrt ..plt
    mov     rax, rbx
    jmp     .out
.fail:
    mov     rdi, [rsp]
    test    rdi, rdi
    jz      .null
    call    sqlite3_close_v2 wrt ..plt
.null:
    xor     eax, eax
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; void db_close(sqlite3* db)
global db_close
db_close:
    push    rbp
    mov     rbp, rsp
    test    rdi, rdi
    jz      .null
    call    sqlite3_close_v2 wrt ..plt
.null:
    pop     rbp
    ret

; i32 db_exec(sqlite3* db, const char* sql) — errmsg freed, code returned
global db_exec
db_exec:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40
    mov     rbx, rdi
    mov     r12, rsi
    mov     qword [rsp], 0
    mov     rdi, rbx
    mov     rsi, r12
    xor     edx, edx
    xor     ecx, ecx
    lea     r8, [rsp]
    call    sqlite3_exec wrt ..plt
    mov     r12d, eax
    mov     rdi, [rsp]
    test    rdi, rdi
    jz      .noerr
    call    sqlite3_free wrt ..plt
.noerr:
    mov     eax, r12d
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; sqlite3_stmt* db_prepare(sqlite3* db, const char* sql)
global db_prepare
db_prepare:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    mov     r12, rsi
    mov     qword [rsp], 0
    mov     rdi, rbx                ; db
    mov     rsi, r12                ; sql
    mov     rdx, -1                 ; nByte: read to NUL
    lea     rcx, [rsp]              ; &stmt
    xor     r8d, r8d                ; pzTail
    call    sqlite3_prepare_v2 wrt ..plt
    test    eax, eax
    jnz     .fail
    mov     rax, [rsp]
    jmp     .out
.fail:
    xor     eax, eax
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_bind_i64(sqlite3_stmt* s, i32 idx, i64 v)
global db_bind_i64
db_bind_i64:
    push    rbp
    mov     rbp, rsp
    movsxd  rsi, esi
    call    sqlite3_bind_int64 wrt ..plt
    pop     rbp
    ret

; i32 db_bind_text(sqlite3_stmt* s, i32 idx, const char* text)
; Binds with SQLITE_TRANSIENT so sqlite copies the string.
global db_bind_text
db_bind_text:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 168
    mov     rbx, rdi                ; stmt
    mov     r12, rsi                ; idx
    mov     r13, rdx                ; text
    ; strlen
    xor     r14, r14
.slen:
    cmp     byte [r13 + r14], 0
    je      .slen_done
    inc     r14
    jmp     .slen
.slen_done:
    mov     rdi, rbx
    mov     rsi, r12
    mov     rdx, r13
    mov     rcx, r14
    mov     r8, -1                  ; SQLITE_TRANSIENT
    call    sqlite3_bind_text wrt ..plt
    add     rsp, 168
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; i32 db_bind_null(sqlite3_stmt* s, i32 idx)
global db_bind_null
db_bind_null:
    push    rbp
    mov     rbp, rsp
    movsxd  rsi, esi
    call    sqlite3_bind_null wrt ..plt
    pop     rbp
    ret

; i32 db_step(sqlite3_stmt* s)
global db_step
db_step:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_step wrt ..plt
    pop     rbp
    ret

; i32 db_reset(sqlite3_stmt* s)
global db_reset
db_reset:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_reset wrt ..plt
    pop     rbp
    ret

; i64 db_column_i64(sqlite3_stmt* s, i32 idx)
global db_column_i64
db_column_i64:
    push    rbp
    mov     rbp, rsp
    movsxd  rsi, esi
    call    sqlite3_column_int64 wrt ..plt
    pop     rbp
    ret

; const char* db_column_text(sqlite3_stmt* s, i32 idx)
global db_column_text
db_column_text:
    push    rbp
    mov     rbp, rsp
    movsxd  rsi, esi
    call    sqlite3_column_text wrt ..plt
    pop     rbp
    ret

; i32 db_finalize(sqlite3_stmt* s)
global db_finalize
db_finalize:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_finalize wrt ..plt
    pop     rbp
    ret

; i64 db_last_insert_rowid(sqlite3* db)
global db_last_insert_rowid
db_last_insert_rowid:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_last_insert_rowid wrt ..plt
    pop     rbp
    ret

; i64 db_changes(sqlite3* db)
global db_changes
db_changes:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_changes wrt ..plt
    pop     rbp
    ret

; const char* db_errmsg(sqlite3* db)
global db_errmsg
db_errmsg:
    push    rbp
    mov     rbp, rsp
    call    sqlite3_errmsg wrt ..plt
    pop     rbp
    ret

section .rodata
pragma_wal:   db "PRAGMA journal_mode=WAL;", 0
pragma_busy:  db "PRAGMA busy_timeout=5000;", 0
pragma_fk:    db "PRAGMA foreign_keys=ON;", 0
