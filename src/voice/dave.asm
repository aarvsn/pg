; -----------------------------------------------------------------------------
; dave.asm — libdave (DAVE E2EE) C API wrapper.
;
;   u16  dave_max_version(void)
;   i64  dave_sess_create(u16 version, const char* self_user_id,
;                         const char* group_id)       -> handle or 0
;   void dave_sess_destroy(handle)
;   i64  dave_sess_key_package(handle, buf_t* out)   -> 1/0
;   void dave_sess_set_external_sender(h, ptr, len)
;   i64  dave_sess_process_proposals(h, ptr, len, buf_t* out) -> 1 out filled
;   void dave_sess_process_commit(h, ptr, len)
;   void dave_sess_process_welcome(h, ptr, len)
;   void dave_sess_reset(handle)
;   i64  dave_sess_key_ratchet(h, const char* self_user_id) -> ratchet or 0
;   i64  dave_enc_create(void)
;   void dave_enc_destroy(enc)
;   void dave_enc_set_ratchet(enc, ratchet)
;   void dave_enc_set_passthrough(enc, u64 on)
;   void dave_enc_assign_ssrc(enc, u32 ssrc)         ; codec = opus
;   i64  dave_enc_encrypt(enc, ssrc, in, in_len, out, cap) -> n / -1
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern buf_reset
extern buf_append
extern pg_log

extern daveMaxSupportedProtocolVersion
extern daveSessionCreate
extern daveSessionDestroy
extern daveSessionInit
extern daveSessionReset
extern daveSessionProcessProposals
extern daveSessionProcessCommit
extern daveSessionProcessWelcome
extern daveSessionSetExternalSender
extern daveSessionGetMarshalledKeyPackage
extern daveSessionGetKeyRatchet
extern daveKeyRatchetDestroy
extern daveEncryptorCreate
extern daveEncryptorDestroy
extern daveEncryptorSetKeyRatchet
extern daveEncryptorSetPassthroughMode
extern daveEncryptorAssignSsrcToCodec
extern daveEncryptorEncrypt
extern daveCommitResultDestroy
extern daveWelcomeResultDestroy
extern daveFree

%define DAVE_CODEC_OPUS     1
%define DAVE_MEDIA_AUDIO    0

section .rodata
m_mod: db "dave", 0
e_enc: db "dave encrypt failed rc=%d", 0

section .text

global dave_max_version
dave_max_version:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveMaxSupportedProtocolVersion
    movzx   eax, ax
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 dave_sess_create(version di, self_user_id rsi, group_id rdx)
; (K=3, sub 24)
; -----------------------------------------------------------------------------
global dave_sess_create
dave_sess_create:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 24
    mov     [rsp + 16], di         ; preserve protocol version
    mov     r12, rsi                ; self user ID
    mov     r13, rdx                ; group ID (voice channel ID)
    ; handle = daveSessionCreate(NULL, NULL, NULL, NULL)
    xor     edi, edi
    xor     esi, esi
    xor     edx, edx
    xor     ecx, ecx
    call    daveSessionCreate
    test    rax, rax
    jz      .out
    mov     rbx, rax                ; full 64-bit session handle
    ; daveSessionInit(session, version, group_id, self_user_id)
    mov     rdi, rbx
    movzx   esi, word [rsp + 16]
    mov     rdx, r13
    mov     rcx, r12
    call    daveSessionInit
    mov     rax, rbx
.out:
    add     rsp, 24
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

global dave_sess_destroy
dave_sess_destroy:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveSessionDestroy
    add     rsp, 16
    pop     rbp
    ret

global dave_sess_reset
dave_sess_reset:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveSessionReset
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 dave_sess_key_package(h rdi, buf_t* rsi) -> 1/0
; Frame: [rsp] h, [rsp+8] buf, [rsp+16] ptr, [rsp+24] len.
; (K=1, sub 32)
; -----------------------------------------------------------------------------
global dave_sess_key_package
dave_sess_key_package:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 40
    mov     [rsp], rdi
    mov     [rsp + 8], rsi
    lea     rsi, [rsp + 16]
    lea     rdx, [rsp + 24]
    call    daveSessionGetMarshalledKeyPackage
    mov     rcx, [rsp + 16]
    test    rcx, rcx
    jz      .none
    mov     rdx, [rsp + 24]
    test    rdx, rdx
    jz      .free_none
    mov     rdi, [rsp + 8]
    call    buf_reset
    mov     rdi, [rsp + 8]
    mov     rsi, [rsp + 16]
    mov     rdx, [rsp + 24]
    call    buf_append
    mov     rdi, [rsp + 16]
    call    daveFree
    mov     eax, 1
    jmp     .out
.free_none:
    mov     rdi, [rsp + 16]
    call    daveFree
.none:
    xor     eax, eax
.out:
    add     rsp, 40
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void dave_sess_set_external_sender(h rdi, ptr rsi, len rdx)
; -----------------------------------------------------------------------------
global dave_sess_set_external_sender
dave_sess_set_external_sender:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveSessionSetExternalSender
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 dave_sess_process_proposals(h rdi, ptr rsi, len rdx, buf_t* rcx)
; Frame: [rsp] h, [rsp+8] buf, [rsp+16] ptr, [rsp+24] len.
; (K=2, sub 32)
; -----------------------------------------------------------------------------
global dave_sess_process_proposals
dave_sess_process_proposals:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     [rsp], rdi              ; h
    mov     rbx, rdx                ; len
    mov     r12, rcx                ; buf out
    ; daveSessionProcessProposals(h, proposals rsi, len rdx,
    ;                             &outptr rcx, &outlen r8)
    mov     rcx, rsi                ; save proposals ptr
    mov     rsi, rcx
    ; (rsi is still proposals; set rcx/r8 to out slots)
    mov     rdx, rbx
    lea     rcx, [rsp + 16]
    lea     r8, [rsp + 24]
    call    daveSessionProcessProposals
    mov     rcx, [rsp + 16]
    test    rcx, rcx
    jz      .none
    mov     rdx, [rsp + 24]
    test    rdx, rdx
    jz      .free_none
    mov     rdi, r12
    call    buf_reset
    mov     rdi, r12
    mov     rsi, [rsp + 16]
    mov     rdx, [rsp + 24]
    call    buf_append
    mov     rdi, [rsp + 16]
    call    daveFree
    mov     eax, 1
    jmp     .out
.free_none:
    mov     rdi, [rsp + 16]
    call    daveFree
.none:
    xor     eax, eax
.out:
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void dave_sess_process_commit(h rdi, ptr rsi, len rdx)
; -----------------------------------------------------------------------------
global dave_sess_process_commit
dave_sess_process_commit:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    call    daveSessionProcessCommit
    mov     rbx, rax
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    daveCommitResultDestroy
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void dave_sess_process_welcome(h rdi, ptr rsi, len rdx)
; -----------------------------------------------------------------------------
global dave_sess_process_welcome
dave_sess_process_welcome:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    call    daveSessionProcessWelcome
    mov     rbx, rax
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    daveWelcomeResultDestroy
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

global dave_sess_key_ratchet
dave_sess_key_ratchet:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveSessionGetKeyRatchet
    add     rsp, 16
    pop     rbp
    ret

global dave_enc_create
dave_enc_create:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveEncryptorCreate
    add     rsp, 16
    pop     rbp
    ret

global dave_enc_destroy
dave_enc_destroy:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveEncryptorDestroy
    add     rsp, 16
    pop     rbp
    ret

global dave_enc_set_ratchet
dave_enc_set_ratchet:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveEncryptorSetKeyRatchet
    add     rsp, 16
    pop     rbp
    ret

global dave_enc_set_passthrough
dave_enc_set_passthrough:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    call    daveEncryptorSetPassthroughMode
    add     rsp, 16
    pop     rbp
    ret

; void dave_enc_assign_ssrc(enc rdi, ssrc esi) — codec = OPUS
global dave_enc_assign_ssrc
dave_enc_assign_ssrc:
    push    rbp
    mov     rbp, rsp
    sub     rsp, 16
    mov     edx, DAVE_CODEC_OPUS
    call    daveEncryptorAssignSsrcToCodec
    add     rsp, 16
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 dave_enc_encrypt(enc rdi, ssrc esi, in rdx, in_len rcx, out r8, cap r9)
; C: daveEncryptorEncrypt(enc rdi, media rsi, ssrc rdx, frame rcx,
;                         frameLen r8, out r9, cap [rsp], written* [rsp+8])
; Frame: [rsp] enc, [rsp+8] in, [rsp+16] in_len, [rsp+24] out,
;        [rsp+32] cap, [rsp+40] written.
; (K=2, sub 48)
; -----------------------------------------------------------------------------
global dave_enc_encrypt
dave_enc_encrypt:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 48
    mov     [rsp], rdi              ; enc
    mov     [rsp + 8], rdx          ; in
    mov     [rsp + 16], rcx         ; in_len
    mov     [rsp + 24], r8          ; out
    mov     [rsp + 32], r9          ; cap
    mov     [rsp + 40], rsi         ; ssrc
    ; call: (enc, AUDIO, ssrc, frame, frameLen, out, cap, &written)
    mov     rdi, [rsp]              ; enc
    xor     esi, esi                ; DAVE_MEDIA_TYPE_AUDIO
    mov     edx, [rsp + 40]         ; ssrc (u32, zero-extends)
    mov     rcx, [rsp + 8]          ; frame
    mov     r8, [rsp + 16]          ; frameLen
    mov     r9, [rsp + 24]          ; out
    lea     rax, [rsp + 40]         ; &written (address stays valid)
    mov     rdx, [rsp + 32]         ; cap value
    push    rax                     ; arg8: bytesWritten*
    push    rdx                     ; arg7: capacity
    call    daveEncryptorEncrypt
    add     rsp, 16
    test    eax, eax
    jnz     .fail
    mov     rax, [rsp + 40]         ; bytes written
    jmp     .out
.fail:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_enc]
    mov     ecx, eax
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    mov     rax, -1
.out:
    add     rsp, 48
    pop     r12
    pop     rbx
    pop     rbp
    ret
