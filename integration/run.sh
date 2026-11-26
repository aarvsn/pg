#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# integration/run.sh — live-network integration checks for PG.
#
# Unlike `make test` (offline unit tests), these checks exercise the real
# network stack against Discord's production endpoints. They are read-only:
# no bot token is required (401 responses are the expected outcome).
#
# Set PG_LIVE_NET=1 and, optionally, PG_TOKEN (a fake 3-part token is fine)
# before running. Exits non-zero on any failure.
# -----------------------------------------------------------------------------
set -u
cd "$(dirname "$0")/.."
FAIL=0
say()  { printf '\033[1m[integration]\033[0m %s\n' "$*"; }
ok()   { printf '  \033[1;32mPASS\033[0m %s\n' "$*"; }
bad()  { printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; FAIL=1; }

if [ "${PG_LIVE_NET:-0}" != "1" ]; then
    say "skipped (set PG_LIVE_NET=1 to run live checks)"
    exit 0
fi

# 1) unit tests that can go live (TLS to discord.com, HTTP/1.1 parse)
say "live TLS + HTTP against discord.com"
if PG_LIVE_NET=1 ./build/test_http >/dev/null 2>&1; then ok "test_http (live)"; else bad "test_http (live)"; fi

# 2) REST: /gateway/bot with no token must yield 401 (reachable, auth-checked)
say "REST auth rejection"
if PG_TOKEN="MTE4NjI5MTIzNDU2Nzg5.fakestub.hmacsig123456" ./build/test_rest >/dev/null 2>&1; then
    ok "test_rest"
else
    bad "test_rest"
fi

# 3) full boot with a fake token: gateway must identify, get closed 4004,
#    log the auth error once, and exit cleanly with code 0.
say "boot → identify → close 4004 → clean exit"
OUT="$(mktemp)"
PG_TOKEN="MTE4NjI5MTIzNDU2Nzg5.fakestub.hmacsig123456" \
PG_DATABASE="$(mktemp -u /tmp/pg-integ-XXXX).sqlite" \
    timeout 60 ./pg >"$OUT" 2>&1
RC=$?
if [ $RC -eq 0 ] && grep -q "gateway closed with 4004" "$OUT" \
                 && grep -q "all shards stopped" "$OUT"; then
    ok "4004 detected, graceful exit (rc=0)"
else
    bad "unexpected boot result (rc=$RC)"
    sed 's/^/    /' "$OUT" | tail -8
fi
rm -f "$OUT" /tmp/pg-integ-*.sqlite*

# 4) no-token boot must fail fast with EX_CONFIG (78) and a clear message
say "config validation"
OUT="$(mktemp)"
env -u PG_TOKEN ./pg >"$OUT" 2>&1
RC=$?
if [ $RC -eq 78 ] && grep -q "PG_TOKEN is not set" "$OUT"; then
    ok "exit 78 with clear message"
else
    bad "expected exit 78, got $RC"
fi
rm -f "$OUT"

if [ $FAIL -eq 0 ]; then say "ALL INTEGRATION CHECKS PASSED"; else say "INTEGRATION FAILURES"; exit 1; fi
