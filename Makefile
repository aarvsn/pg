# -----------------------------------------------------------------------------
# PG — Discord music bot in pure x86-64 Assembly (NASM, Linux, System V ABI)
#
# The gcc driver is used ONLY as a linker driver (crt + dynamic libs);
# every translation unit is hand-written NASM.  See docs/ARCHITECTURE.md.
# -----------------------------------------------------------------------------

NASM           ?= $(shell command -v nasm 2>/dev/null || echo tools/usr/bin/nasm)
NASMFLAGS      := -f elf64 -I include/
DEBUGFLAGS     := -g -F dwarf -dPG_DEBUG
RELEASEFLAGS   := -Ox

BUILD_DIR      := build
BIN            := pg

CC             ?= gcc
# -no-pie: absolute addressing allowed in hand-written asm
LDFLAGS        := -no-pie
LDLIBS         := -lssl -lcrypto -l:libsodium.so.23 -lopus -lsqlite3 \
	          -l:libavformat.so.60 -l:libavcodec.so.60 \
	          -l:libavutil.so.58 -l:libswresample.so.4 \
	          -lpthread -ldl -lm

# libdave (DAVE E2EE) — static libs built by scripts/build-libdave.sh into
# third_party/dave-dist (project-local, self-contained tree).
DAVE_DIR       ?= third_party/dave-dist
DAVE_LIBS      := $(DAVE_DIR)/lib/libdave.a $(DAVE_DIR)/lib/libmlspp.a \
	          $(DAVE_DIR)/lib/libbytes.a $(DAVE_DIR)/lib/libhpke.a \
	          $(DAVE_DIR)/lib/libtls_syntax.a

# ----------------------------- sources --------------------------------------
UTIL_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/utils/memory.asm src/utils/string.asm src/utils/buffer.asm \
    src/utils/logging.asm src/utils/config.asm src/utils/json.asm)

NET_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/net/socket.asm src/net/tls.asm src/net/http.asm src/net/ws.asm)

DB_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/database/sqlite.asm src/database/migrations.asm)

DISCORD_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/discord/rest.asm src/discord/gateway.asm src/discord/sharding.asm \
    src/discord/interactions.asm src/discord/commands.asm)

MUSIC_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/music/queue.asm src/music/decode.asm src/music/resolver.asm \
    src/music/youtube.asm src/music/player.asm)

VOICE_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/voice/encryption.asm src/voice/transport.asm src/voice/dave.asm \
    src/voice/connection.asm src/voice/playback.asm)

CMD_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,\
    src/commands/setup.asm src/commands/play.asm src/commands/pause.asm \
    src/commands/resume.asm src/commands/skip.asm src/commands/stop.asm \
    src/commands/queue.asm src/commands/nowplaying.asm \
    src/commands/volume.asm src/commands/leave.asm src/commands/help.asm)

MAIN_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o, src/main.asm)

ALL_SRCS := $(wildcard src/*.asm src/*/*.asm)
ALL_OBJS := $(patsubst src/%.asm,$(BUILD_DIR)/%.o,$(ALL_SRCS))

CORE_OBJS := $(UTIL_OBJS) $(NET_OBJS) $(DB_OBJS) $(DISCORD_OBJS) \
	     $(MUSIC_OBJS) $(VOICE_OBJS) $(CMD_OBJS)

TESTLIB := $(BUILD_DIR)/tests/testlib.o

# module object shorthands for test links
U_MEM := $(BUILD_DIR)/utils/memory.o
U_STR := $(BUILD_DIR)/utils/string.o
U_BUF := $(BUILD_DIR)/utils/buffer.o
U_LOG := $(BUILD_DIR)/utils/logging.o
U_CFG := $(BUILD_DIR)/utils/config.o
U_JSON := $(BUILD_DIR)/utils/json.o
N_SOCK := $(BUILD_DIR)/net/socket.o
N_TLS := $(BUILD_DIR)/net/tls.o
N_HTTP := $(BUILD_DIR)/net/http.o
N_WS := $(BUILD_DIR)/net/ws.o
D_SQL := $(BUILD_DIR)/database/sqlite.o
D_MIG := $(BUILD_DIR)/database/migrations.o
D_GW  := $(BUILD_DIR)/discord/gateway.o
V_ENC := $(BUILD_DIR)/voice/encryption.o
M_DEC := $(BUILD_DIR)/music/decode.o

BASE_OBJS := $(U_MEM) $(U_STR) $(U_BUF) $(U_LOG)

TESTS := test_util test_json test_config test_sqlite test_queue \
	 test_shard test_rtp test_opus test_decode \
	 test_http test_ws test_gateway test_youtube test_rest
TEST_BINS := $(addprefix $(BUILD_DIR)/,$(TESTS))

.PHONY: all release debug clean rebuild test check-deps install help

all: release

release: NASMFLAGS += $(RELEASEFLAGS)
release: $(BIN)

debug: NASMFLAGS += $(DEBUGFLAGS)
debug: $(BIN)

$(BIN): $(ALL_OBJS)
	$(CC) $(LDFLAGS) -o $@ $(ALL_OBJS) $(LDLIBS) $(DAVE_LIBS) -lstdc++

$(BUILD_DIR)/%.o: src/%.asm include/pg.inc
	@mkdir -p $(dir $@)
	$(NASM) $(NASMFLAGS) -o $@ $<

$(BUILD_DIR)/tests/%.o: tests/%.asm include/pg.inc include/test.inc
	@mkdir -p $(dir $@)
	$(NASM) $(NASMFLAGS) -I include/ -o $@ $<

# ----------------------------- tests ----------------------------------------
# Each test links only the modules it needs.

$(BUILD_DIR)/test_util: $(BUILD_DIR)/tests/test_util.o $(TESTLIB) $(BASE_OBJS)
	$(CC) $(LDFLAGS) -o $@ $^ -lpthread

$(BUILD_DIR)/test_json: $(BUILD_DIR)/tests/test_json.o $(TESTLIB) $(BASE_OBJS) $(U_JSON)
	$(CC) $(LDFLAGS) -o $@ $^

$(BUILD_DIR)/test_config: $(BUILD_DIR)/tests/test_config.o $(TESTLIB) $(BASE_OBJS) $(U_CFG)
	$(CC) $(LDFLAGS) -o $@ $^ -lpthread

$(BUILD_DIR)/test_sqlite: $(BUILD_DIR)/tests/test_sqlite.o $(TESTLIB) $(BASE_OBJS) $(D_SQL) $(D_MIG)
	$(CC) $(LDFLAGS) -o $@ $^ -lsqlite3 -lpthread

$(BUILD_DIR)/test_queue: $(BUILD_DIR)/tests/test_queue.o $(TESTLIB) $(BASE_OBJS) $(BUILD_DIR)/music/queue.o
	$(CC) $(LDFLAGS) -o $@ $^ -lpthread

$(BUILD_DIR)/test_shard: $(BUILD_DIR)/tests/test_shard.o $(TESTLIB) $(BASE_OBJS) $(U_JSON) $(N_SOCK) $(N_TLS) $(N_HTTP) $(N_WS) $(D_GW) $(BUILD_DIR)/discord/sharding.o
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

$(BUILD_DIR)/test_rtp: $(BUILD_DIR)/tests/test_rtp.o $(TESTLIB) $(BASE_OBJS) $(V_ENC)
	$(CC) $(LDFLAGS) -o $@ $^ -l:libsodium.so.23 -lpthread

$(BUILD_DIR)/test_opus: $(BUILD_DIR)/tests/test_opus.o $(TESTLIB) $(BASE_OBJS)
	$(CC) $(LDFLAGS) -o $@ $^ -lopus -lpthread

$(BUILD_DIR)/test_decode: $(BUILD_DIR)/tests/test_decode.o $(TESTLIB) $(BASE_OBJS) $(M_DEC)
	$(CC) $(LDFLAGS) -o $@ $^ \
	  -l:libavformat.so.60 -l:libavcodec.so.60 -l:libavutil.so.58 -l:libswresample.so.4 -lpthread

$(BUILD_DIR)/test_http: $(BUILD_DIR)/tests/test_http.o $(TESTLIB) $(BASE_OBJS) $(N_SOCK) $(N_TLS) $(N_HTTP)
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

$(BUILD_DIR)/test_ws: $(BUILD_DIR)/tests/test_ws.o $(TESTLIB) $(BASE_OBJS) $(N_SOCK) $(N_TLS) $(N_HTTP) $(N_WS)
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

$(BUILD_DIR)/test_gateway: $(BUILD_DIR)/tests/test_gateway.o $(TESTLIB) $(BASE_OBJS) $(N_SOCK) $(N_TLS) $(N_HTTP) $(N_WS) $(U_JSON) $(D_GW)
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

$(BUILD_DIR)/test_youtube: $(BUILD_DIR)/tests/test_youtube.o $(TESTLIB) $(BASE_OBJS) $(U_JSON) $(N_SOCK) $(N_TLS) $(N_HTTP) $(BUILD_DIR)/discord/rest.o $(BUILD_DIR)/music/youtube.o
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

$(BUILD_DIR)/test_rest: $(BUILD_DIR)/tests/test_rest.o $(TESTLIB) $(BASE_OBJS) $(N_SOCK) $(N_TLS) $(N_HTTP) $(U_JSON) $(BUILD_DIR)/discord/rest.o
	$(CC) $(LDFLAGS) -o $@ $^ -lssl -lcrypto -lpthread

test: $(TEST_BINS)
	@set -e; fail=0; \
	for t in $(TEST_BINS); do \
	  echo "== $$t"; $$t || fail=1; \
	done; \
	if [ $$fail -ne 0 ]; then echo "TESTS FAILED"; exit 1; fi; \
	echo "ALL TESTS PASSED"

# Integration tests (live network)
integration: test
	@bash integration/run.sh || true

# ----------------------------- misc -----------------------------------------
check-deps:
	@echo "nasm:      $$( $(NASM) -v 2>&1 || echo MISSING )"
	@echo "gcc:       $$( gcc --version | head -1 )"
	@for lib in libssl.so libcrypto.so libsodium.so libopus.so libsqlite3.so; do \
	  ldconfig -p | grep -q "$$lib " && echo "$$lib: ok" || echo "$$lib: MISSING"; \
	done
	@for lib in libavformat.so.60 libavcodec.so.60 libavutil.so.58 libswresample.so.4; do \
	  ldconfig -p | grep -q "$$lib " && echo "$$lib: ok" || echo "$$lib: MISSING"; \
	done
	@if [ -f $(DAVE_DIR)/lib/libdave.a ]; then echo "libdave: ok"; else echo "libdave: MISSING (run scripts/build-libdave.sh)"; fi

clean:
	rm -rf $(BUILD_DIR) $(BIN)

rebuild: clean all

install: release
	install -Dm755 $(BIN) $(DESTDIR)/usr/local/bin/$(BIN)

help:
	@echo "Targets: all/release debug clean rebuild test check-deps install"
