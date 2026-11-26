; -----------------------------------------------------------------------------
; decode.asm — audio decode/resample to s16 stereo 48 kHz via libav.
;
;   dec_ctx* dec_open(const char* url)     ; file path or http(s) URL
;   u64 dec_duration_ms(dec_ctx* d)
;   i64 dec_read(dec_ctx* d, s16* out, u64 max_frames)
;         frames = samples per channel written; 0 = EOF; -1 = error
;   void dec_close(dec_ctx* d)
;
; Struct offsets hardcoded for FFmpeg 7.1 (libav*.so.61/59/5) — regenerate
; with scripts/av_offsets.c when upgrading the ABI.
; -----------------------------------------------------------------------------

%include "pg.inc"

default rel

extern pg_malloc
extern pg_zalloc
extern pg_free
extern pg_log
extern memcpy_fast

extern avformat_network_init
extern avformat_open_input
extern avformat_find_stream_info
extern av_find_best_stream
extern avformat_close_input
extern avcodec_find_decoder
extern avcodec_alloc_context3
extern avcodec_parameters_to_context
extern avcodec_open2
extern avcodec_free_context
extern avcodec_send_packet
extern avcodec_receive_frame
extern av_packet_alloc
extern av_packet_free
extern av_packet_unref
extern av_read_frame
extern av_frame_alloc
extern av_frame_free
extern av_frame_unref
extern swr_alloc_set_opts2
extern swr_init
extern swr_free
extern swr_convert
extern av_channel_layout_default

; ---- FFmpeg 7.1 ABI constants (see scripts/av_offsets.c) --------------------
%define AVFMT_DURATION     104    ; AVFormatContext.duration (i64, AV_TIME_BASE)
%define AVFMT_STREAMS      48     ; AVFormatContext.streams
%define AVFMT_NB_STREAMS   44     ; AVFormatContext.nb_streams
%define AVS_CODECPAR       16     ; AVStream.codecpar
%define AVS_TIME_BASE      32     ; AVStream.time_base (AVRational: num,den)
%define AVS_DURATION       48     ; AVStream.duration
%define AVCP_CODEC_ID      4
%define AVCP_FORMAT        44
%define AVCP_CH_LAYOUT     128    ; AVChannelLayout (24 bytes)
%define AVCP_SAMPLE_RATE   152
%define AVCCTX_CH_LAYOUT   352
%define AVF_NB_SAMPLES     112
%define AVF_DATA           0
%define AVF_EXTENDED_DATA  96
%define AVPKT_DATA         24
%define AVPKT_SIZE         32
%define AVPKT_STREAM_INDEX 36

%define AVMEDIA_TYPE_AUDIO    1
%define AV_SAMPLE_FMT_S16     1
%define AVERROR_EAGAIN        -11
%define AVERROR_EOF           -541478725   ; -(int)MKTAG('E','O','F',' ')

%define OUT_RATE           48000
%define OUT_CHANNELS       2

section .rodata
m_mod:   db "decode", 0
e_open:  db "avformat_open_input failed for %s", 0
e_info:  db "avformat_find_stream_info failed", 0
e_astream: db "no audio stream in %s", 0
e_codec: db "decoder for codec id %d not found", 0
e_cctx:  db "avcodec_alloc_context3 failed", 0
e_par:   db "avcodec_parameters_to_context failed", 0
e_open2: db "avcodec_open2 failed", 0
e_swr:   db "swr setup failed", 0
e_pkt:   db "av_packet_alloc failed", 0
e_frame: db "av_frame_alloc failed", 0
i_open:  db "opened %s: %u Hz, %d ch, dur %u ms", 0

section .text



; -----------------------------------------------------------------------------
; internal: dec_free_parts(dec rdi) — frees everything except the ctx itself.
; Also used by dec_open failure paths.  (K=1, sub 8)
; -----------------------------------------------------------------------------
dec_free_parts:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    cmp     qword [rbx + dec_ctx.frame], 0
    je      .nf
    lea     rdi, [rbx + dec_ctx.frame]
    call    av_frame_free
.nf:
    cmp     qword [rbx + dec_ctx.pkt], 0
    je      .np
    lea     rdi, [rbx + dec_ctx.pkt]
    call    av_packet_free
.np:
    cmp     qword [rbx + dec_ctx.swr], 0
    je      .ns
    lea     rdi, [rbx + dec_ctx.swr]
    call    swr_free
.ns:
    cmp     qword [rbx + dec_ctx.codec], 0
    je      .nc
    lea     rdi, [rbx + dec_ctx.codec]
    call    avcodec_free_context
.nc:
    cmp     qword [rbx + dec_ctx.fmt], 0
    je      .nx
    lea     rdi, [rbx + dec_ctx.fmt]
    call    avformat_close_input
.nx:
    mov     rdi, [rbx + dec_ctx.rbuf]
    test    rdi, rdi
    jz      .nr
    call    pg_free
    mov     qword [rbx + dec_ctx.rbuf], 0
.nr:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; dec_ctx* dec_open(url rdi)
; Frame: [rsp] url, [rsp+8] d, [rsp+16] codecpar, [rsp+24] codec,
;        [rsp+32] stream, [rsp+40] in_rate, [rsp+48..71] out layout(24),
;        [rsp+72..95] in layout(24), [rsp+96] swr_rc.
; (K=3, sub 104)
; -----------------------------------------------------------------------------
global dec_open
dec_open:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 104
    mov     [rsp], rdi
    ; one-time network init (idempotent)
    call    avformat_network_init
    mov     rdi, DEC_CTX_SIZE
    call    pg_zalloc
    test    rax, rax
    jz      .fail_quiet
    mov     [rsp + 8], rax
    mov     rbx, rax
    ; avformat_open_input(&d->fmt, url, NULL, NULL)
    lea     rdi, [rbx + dec_ctx.fmt]
    mov     rsi, [rsp]
    xor     edx, edx
    xor     ecx, ecx
    call    avformat_open_input
    test    eax, eax
    jnz     .fail_open
    ; find_stream_info(fmt, NULL)
    mov     rdi, [rbx + dec_ctx.fmt]
    xor     esi, esi
    call    avformat_find_stream_info
    test    eax, eax
    js      .fail_info
    ; best audio stream
    mov     rdi, [rbx + dec_ctx.fmt]
    mov     esi, AVMEDIA_TYPE_AUDIO
    mov     edx, -1
    mov     ecx, -1
    xor     r8d, r8d
    xor     r9d, r9d
    call    av_find_best_stream
    cmp     eax, 0
    jl      .fail_astream
    movsx   rax, eax
    mov     [rbx + dec_ctx.sidx], rax
    ; stream = fmt->streams[sidx]
    mov     rax, [rbx + dec_ctx.fmt]
    mov     rax, [rax + AVFMT_STREAMS]
    mov     rcx, [rbx + dec_ctx.sidx]
    mov     rax, [rax + rcx*8]
    mov     [rbx + dec_ctx.stream], rax
    mov     [rsp + 32], rax
    ; codecpar
    mov     rax, [rax + AVS_CODECPAR]
    mov     [rsp + 16], rax
    ; in_rate = codecpar->sample_rate
    mov     eax, [rax + AVCP_SAMPLE_RATE]
    mov     [rsp + 40], rax
    ; codec = avcodec_find_decoder(codecpar->codec_id)
    mov     rax, [rsp + 16]
    mov     edi, [rax + AVCP_CODEC_ID]
    call    avcodec_find_decoder
    test    rax, rax
    jz      .fail_codec
    mov     [rsp + 24], rax
    ; codec ctx
    mov     rdi, rax
    call    avcodec_alloc_context3
    test    rax, rax
    jz      .fail_cctx
    mov     [rbx + dec_ctx.codec], rax
    ; avcodec_parameters_to_context(codec, codecpar)
    mov     rdi, rax
    mov     rsi, [rsp + 16]
    call    avcodec_parameters_to_context
    test    eax, eax
    js      .fail_par
    ; avcodec_open2(codec, dec, NULL)
    mov     rdi, [rbx + dec_ctx.codec]
    mov     rsi, [rsp + 24]
    xor     edx, edx
    call    avcodec_open2
    test    eax, eax
    js      .fail_open2
    ; out layout = av_channel_layout_default(&out, 2)
    lea     rdi, [rsp + 48]
    mov     esi, OUT_CHANNELS
    call    av_channel_layout_default
    ; in layout = copy of codecpar->ch_layout
    lea     rdi, [rsp + 72]
    mov     rsi, [rsp + 16]
    add     rsi, AVCP_CH_LAYOUT
    mov     edx, 24
    call    memcpy_fast
    ; swr_alloc_set_opts2(&d->swr, &out, S16, 48000, &in, in_fmt, in_rate, 0, NULL)
    lea     rdi, [rbx + dec_ctx.swr]
    lea     rsi, [rsp + 48]
    mov     edx, AV_SAMPLE_FMT_S16
    mov     ecx, OUT_RATE
    lea     r8, [rsp + 72]
    mov     rax, [rsp + 16]
    mov     r9d, [rax + AVCP_FORMAT]       ; in_fmt
    ; 3 stack args: in_rate, log_offset, log_ctx (body is 0-aligned -> pad 8)
    mov     rax, [rsp + 40]
    sub     rsp, 8
    push    0                              ; log_ctx (arg9)
    push    0                              ; log_offset (arg8)
    push    rax                            ; in_rate (arg7)
    call    swr_alloc_set_opts2
    add     rsp, 32
    test    eax, eax
    jnz     .fail_swr
    ; swr_init
    mov     rdi, [rbx + dec_ctx.swr]
    call    swr_init
    test    eax, eax
    js      .fail_swr
    ; packet + frame
    call    av_packet_alloc
    test    rax, rax
    jz      .fail_pkt
    mov     [rbx + dec_ctx.pkt], rax
    call    av_frame_alloc
    test    rax, rax
    jz      .fail_frame
    mov     [rbx + dec_ctx.frame], rax
    ; rbuf
    mov     rdi, DEC_RBUF_BYTES
    call    pg_malloc
    test    rax, rax
    jz      .fail_frame
    mov     [rbx + dec_ctx.rbuf], rax
    ; duration: prefer stream duration * time_base
    mov     r12, [rsp + 8]                 ; d (safe in r12)
    mov     rax, [rsp + 32]
    mov     rcx, [rax + AVS_DURATION]
    test    rcx, rcx
    jle     .dur_fmt
    mov     r13d, [rax + AVS_TIME_BASE]      ; num
    mov     ebp, [rax + AVS_TIME_BASE + 4]   ; den (rbp free here)
    mov     rax, rcx
    movsx   rcx, r13d
    imul    rax, rcx
    imul    rax, 1000
    xor     edx, edx
    test    ebp, ebp
    jz      .dur_zero
    mov     rcx, rbp
    movsx   rcx, ecx
    div     rcx
.dur_zero:
    mov     [r12 + dec_ctx.dur_ms], rax
    jmp     .dur_done
.dur_fmt:
    mov     r12, [rsp + 8]
    mov     rax, [rbx + dec_ctx.fmt]
    mov     rcx, [rax + AVFMT_DURATION]
    test    rcx, rcx
    jle     .dur_zero2
    mov     rax, rcx
    xor     edx, edx
    mov     esi, 1000
    div     rsi
    mov     [r12 + dec_ctx.dur_ms], rax
    jmp     .dur_done
.dur_zero2:
    mov     qword [r12 + dec_ctx.dur_ms], 0
.dur_done:
    mov     rbx, [rsp + 8]
    mov     rdi, LOG_INFO
    lea     rsi, [m_mod]
    lea     rdx, [i_open]
    mov     rcx, [rsp]                     ; url
    mov     r8, [rsp + 40]                 ; in_rate
    mov     r9d, [rsp + 72 + 4]            ; in nb_channels
    sub     rsp, 16
    mov     rax, [rbx + dec_ctx.dur_ms]
    mov     [rsp], rax                     ; 6th: dur
    mov     qword [rsp + 8], 0
    call    pg_log
    add     rsp, 16
    mov     rax, rbx
    jmp     .out
; ---- failure paths ----
.fail_open:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_open]
    mov     rcx, [rsp]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_info:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_info]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_astream:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_astream]
    mov     rcx, [rsp]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_codec:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_codec]
    mov     rcx, [rsp + 16]
    mov     ecx, [rcx + AVCP_CODEC_ID]
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_cctx:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_cctx]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_par:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_par]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_open2:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_open2]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_swr:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_swr]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_pkt:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_pkt]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_frame:
    mov     rdi, LOG_ERROR
    lea     rsi, [m_mod]
    lea     rdx, [e_frame]
    xor     ecx, ecx
    xor     r8d, r8d
    xor     r9d, r9d
    call    pg_log
    jmp     .fail_free
.fail_free:
    mov     rbx, [rsp + 8]
    test    rbx, rbx
    jz      .fail_quiet
    mov     rdi, rbx
    call    dec_free_parts
    mov     rdi, rbx
    call    pg_free
.fail_quiet:
    xor     eax, eax
.out:
    add     rsp, 104
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; u64 dec_duration_ms(d rdi)
; -----------------------------------------------------------------------------
global dec_duration_ms
dec_duration_ms:
    push    rbp
    mov     rbp, rsp
    mov     rax, [rdi + dec_ctx.dur_ms]
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; internal: dec_fill(d rdi) -> 1 got PCM into rbuf / 0 nothing more
; One receive-or-read step; loops internally until PCM or EOF.
; Frame: [rsp] d, [rsp+8] ret, [rsp+16] n_out, [rsp+24] out_ptrs[0],
;        [rsp+32] out_ptrs[1..7](56), [rsp+88] send_eof.
; (K=1, sub 96)
; -----------------------------------------------------------------------------
dec_fill:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 104
    mov     rbx, rdi
    mov     qword [rsp + 88], 0
.step:
    cmp     qword [rbx + dec_ctx.eof], 0
    jne     .done0
    ; receive a frame
    mov     rdi, [rbx + dec_ctx.codec]
    mov     rsi, [rbx + dec_ctx.frame]
    call    avcodec_receive_frame
    cmp     eax, 0
    jne     .recv_err
    ; frame available -> swr_convert into rbuf
    mov     qword [rsp + 24], 0          ; out_ptrs[0] set below
    mov     rax, [rbx + dec_ctx.rbuf]
    mov     [rsp + 24], rax
    mov     rdi, [rbx + dec_ctx.swr]
    lea     rsi, [rsp + 24]              ; out plane ptrs
    mov     rdx, DEC_RBUF_BYTES / 4      ; out_count (frames, s16 stereo=4B)
    mov     rcx, [rbx + dec_ctx.frame]
    mov     rcx, [rcx + AVF_EXTENDED_DATA]
    mov     r8, [rbx + dec_ctx.frame]
    mov     r8d, [r8 + AVF_NB_SAMPLES]   ; in_count
    call    swr_convert
    cmp     eax, 0
    jle     .unref
    ; rbuf_len = n_out * 4
    movsx   rax, eax
    shl     rax, 2
    mov     [rbx + dec_ctx.rbuf_len], rax
    mov     qword [rbx + dec_ctx.rbuf_pos], 0
    mov     rdi, [rbx + dec_ctx.frame]
    call    av_frame_unref
    mov     eax, 1
    jmp     .out
.unref:
    mov     rdi, [rbx + dec_ctx.frame]
    call    av_frame_unref
    jmp     .step
.recv_err:
    cmp     eax, AVERROR_EAGAIN
    je      .need_input
    cmp     eax, AVERROR_EOF
    je      .decoder_eof
    ; hard error
    mov     qword [rbx + dec_ctx.eof], 1
    jmp     .done0
.need_input:
    ; read next packet
    mov     rdi, [rbx + dec_ctx.fmt]
    mov     rsi, [rbx + dec_ctx.pkt]
    call    av_read_frame
    test    eax, eax
    jnz     .demux_eof
    ; skip other streams
    mov     rax, [rbx + dec_ctx.pkt]
    mov     eax, [rax + AVPKT_STREAM_INDEX]
    movsx   rax, eax
    cmp     rax, [rbx + dec_ctx.sidx]
    jne     .pkt_skip
    mov     rdi, [rbx + dec_ctx.codec]
    mov     rsi, [rbx + dec_ctx.pkt]
    call    avcodec_send_packet
    ; fall through to unref
.pkt_skip:
    mov     rdi, [rbx + dec_ctx.pkt]
    call    av_packet_unref
    jmp     .step
.demux_eof:
    ; flush decoder once
    cmp     qword [rsp + 88], 0
    jne     .mark_eof
    mov     qword [rsp + 88], 1
    mov     rdi, [rbx + dec_ctx.codec]
    xor     esi, esi
    call    avcodec_send_packet
    jmp     .step
.decoder_eof:
    ; flush swr: swr_convert(swr, out, cap, NULL, 0)
    mov     rax, [rbx + dec_ctx.rbuf]
    mov     [rsp + 24], rax
    mov     rdi, [rbx + dec_ctx.swr]
    lea     rsi, [rsp + 24]
    mov     rdx, DEC_RBUF_BYTES / 4
    xor     ecx, ecx
    xor     r8d, r8d
    call    swr_convert
    cmp     eax, 0
    jle     .mark_eof
    movsx   rax, eax
    shl     rax, 2
    mov     [rbx + dec_ctx.rbuf_len], rax
    mov     qword [rbx + dec_ctx.rbuf_pos], 0
    mov     eax, 1
    jmp     .out
.mark_eof:
    mov     qword [rbx + dec_ctx.eof], 1
.done0:
    xor     eax, eax
.out:
    add     rsp, 104
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; i64 dec_read(d rdi, out rsi, max_frames rdx)
; Frame: [rsp] d, [rsp+8] out, [rsp+16] frames_left, [rsp+24] total.
; (K=2, sub 32)
; -----------------------------------------------------------------------------
global dec_read
dec_read:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 32
    mov     rbx, rdi
    mov     [rsp + 8], rsi
    mov     [rsp + 16], rdx
    mov     qword [rsp + 24], 0
.loop:
    cmp     qword [rsp + 16], 0
    je      .done
    ; bytes available in rbuf?
    mov     rax, [rbx + dec_ctx.rbuf_len]
    sub     rax, [rbx + dec_ctx.rbuf_pos]
    test    rax, rax
    jnz     .have
    ; refill
    mov     rdi, rbx
    call    dec_fill
    test    eax, eax
    jz      .done                  ; EOF
    jmp     .loop
.have:
    ; avail bytes -> frames; cap by frames_left
    mov     rcx, rax
    shr     rcx, 2                 ; frames available
    cmp     rcx, [rsp + 16]
    jbe     .cap_ok
    mov     rcx, [rsp + 16]
.cap_ok:
    ; copy rcx frames (rcx*4 bytes) from rbuf+pos to out+total*4
    mov     rdi, [rsp + 8]
    mov     rax, [rsp + 24]
    lea     rdi, [rdi + rax*4]
    mov     rsi, [rbx + dec_ctx.rbuf]
    add     rsi, [rbx + dec_ctx.rbuf_pos]
    mov     rdx, rcx
    shl     rdx, 2
    ; byte copy
    xor     r8, r8
.cpy:
    cmp     r8, rdx
    jae     .cpd
    movzx   eax, byte [rsi + r8]
    mov     [rdi + r8], al
    inc     r8
    jmp     .cpy
.cpd:
    ; advance
    add     [rbx + dec_ctx.rbuf_pos], rdx
    add     [rsp + 24], rcx
    sub     [rsp + 16], rcx
    ; compact: if pos == len, reset both
    mov     rax, [rbx + dec_ctx.rbuf_pos]
    cmp     rax, [rbx + dec_ctx.rbuf_len]
    jne     .loop
    mov     qword [rbx + dec_ctx.rbuf_pos], 0
    mov     qword [rbx + dec_ctx.rbuf_len], 0
    jmp     .loop
.done:
    mov     rax, [rsp + 24]
    add     rsp, 32
    pop     r12
    pop     rbx
    pop     rbp
    ret

; -----------------------------------------------------------------------------
; void dec_close(d rdi)
; -----------------------------------------------------------------------------
global dec_close
dec_close:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    test    rbx, rbx
    jz      .out
    mov     rdi, rbx
    call    dec_free_parts
    mov     rdi, rbx
    call    pg_free
.out:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
