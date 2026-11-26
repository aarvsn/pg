#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# build-libdave.sh — build libdave (Discord DAVE E2EE) + its dependencies
# (mlspp & friends) into third_party/, project-local so the tree is
# self-contained and survives sandbox recycles.
#
# Inputs (all optional):
#   DAVE_SRC     dir with the libdave checkout        (default: third_party/libdave-src)
#   MLSPP_SRC    dir with the cisco/mlspp checkout    (default: third_party/mlspp-src)
#   NLOHMSN_SRC  dir with nlohmann/json checkout      (default: third_party/nlohmann-src)
#   VENV_DIR     python venv providing cmake+ninja    (default: third_party/venv)
#
# Outputs:
#   third_party/deps/       nlohmann-json + mlspp install (libmlspp.a, libbytes.a,
#                           libhpke.a, libtls_syntax.a, MLSPPConfig.cmake)
#   third_party/dave-dist/  libdave.a + include/dave/ + licenses/
#
# The PG Makefile links exactly these archives (DAVE_DIR=third_party/dave-dist).
#
# Version pins (see also the libdave vcpkg overlay port
# cpp/vcpkg-alts/overlay-ports/mlspp):
#   libdave   main @ b5463c4  (== tag "v1.3.0/cpp")
#   mlspp     cisco/mlspp @ 1cc50a124a3bc4e143a787ec934280dc70c1034d
#   nlohmann  v3.11.3
#
# Requires: git, g++ >= 12 (C++17), OpenSSL >= 3 headers, python3+venv (for
# cmake/ninja if the system lacks them), network access to github.com.
# -----------------------------------------------------------------------------
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TP="$ROOT/third_party"
DAVE_SRC="${DAVE_SRC:-$TP/libdave-src}"
MLSPP_SRC="${MLSPP_SRC:-$TP/mlspp-src}"
NLOHMSN_SRC="${NLOHMSN_SRC:-$TP/nlohmann-src}"
VENV_DIR="${VENV_DIR:-$TP/venv}"

DAVE_COMMIT="b5463c443df74db75a713c775b09a847621e6d62"          # main == v1.3.0/cpp
MLSPP_COMMIT="1cc50a124a3bc4e143a787ec934280dc70c1034d"
NLOHMANN_TAG="v3.11.3"

log() { printf '\033[1;32m[dave-build]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[dave-build] FAIL:\033[0m %s\n' "$*" >&2; exit 1; }

# --- toolchain: prefer system cmake/ninja, fall back to the project venv -----
if command -v cmake >/dev/null && command -v ninja >/dev/null; then
    CMAKE=cmake; NINJA=ninja
else
    [ -x "$VENV_DIR/bin/cmake" ] || {
        log "creating venv with cmake+ninja at $VENV_DIR"
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" -q install cmake ninja
    }
    CMAKE="$VENV_DIR/bin/cmake"; NINJA="$VENV_DIR/bin/ninja"
fi
log "using $("$CMAKE" --version | head -1)"

# --- sources ------------------------------------------------------------------
clone_pin() { # clone_pin <url> <commit-or-tag> <dest>
    local url=$1 pin=$2 dest=$3
    if [ ! -d "$dest/.git" ]; then
        log "cloning $url -> $dest"
        git clone -q "$url" "$dest"
    fi
    git -C "$dest" fetch -q origin || true
    git -C "$dest" checkout -q "$pin" || die "cannot check out $pin in $dest"
    log "$dest @ $(git -C "$dest" rev-parse --short HEAD)"
}

clone_pin https://github.com/discord/libdave.git "$DAVE_COMMIT"  "$DAVE_SRC"
clone_pin https://github.com/cisco/mlspp.git    "$MLSPP_COMMIT" "$MLSPP_SRC"
clone_pin https://github.com/nlohmann/json.git  "$NLOHMANN_TAG" "$NLOHMSN_SRC"

# --- 1) nlohmann-json (header-only; provides nlohmann_jsonConfig.cmake) -------
log "building nlohmann-json"
"$CMAKE" -S "$NLOHMSN_SRC" -B "$TP/build-nlohmann" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$TP/deps" \
    -DJSON_BuildTests=OFF -DJSON_Install=ON >/dev/null
"$NINJA" -C "$TP/build-nlohmann" >/dev/null
"$CMAKE" --install "$TP/build-nlohmann" >/dev/null

# --- 2) mlspp -----------------------------------------------------------------
# The official libdave vcpkg overlay port strips mls_ds + mls_vectors (GCC
# -Werror false positives) and builds with:
#   -DDISABLE_GREASE=ON -DMLS_CXX_NAMESPACE=mlspp
# (libdave expects the mlspp namespace, not the default `mls`.)
log "building mlspp (namespace=mlspp, DISABLE_GREASE=ON)"
sed -i 's|add_subdirectory(mls_ds)||; s|add_subdirectory(mls_vectors)||' \
    "$MLSPP_SRC/lib/CMakeLists.txt"
"$CMAKE" -S "$MLSPP_SRC" -B "$TP/build-mlspp" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$TP/deps" \
    -DCMAKE_PREFIX_PATH="$TP/deps" \
    -DDISABLE_GREASE=ON -DMLS_CXX_NAMESPACE=mlspp >/dev/null
"$NINJA" -C "$TP/build-mlspp" >/dev/null
"$CMAKE" --install "$TP/build-mlspp" >/dev/null
for lib in mlspp bytes hpke tls_syntax; do
    [ -f "$TP/deps/lib/lib$lib.a" ] || die "mlspp install missing lib$lib.a"
done

# --- 3) libdave itself ---------------------------------------------------------
log "building libdave"
rm -rf "$TP/build-dave" "$TP/dave-dist"
"$CMAKE" -S "$DAVE_SRC/cpp" -B "$TP/build-dave" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$TP/dave-dist" \
    -DCMAKE_PREFIX_PATH="$TP/deps" >/dev/null
"$NINJA" -C "$TP/build-dave" >/dev/null
"$CMAKE" --install "$TP/build-dave" >/dev/null
[ -f "$TP/dave-dist/lib/libdave.a" ] || die "libdave.a missing"

# --- 4) consolidate every static lib into dave-dist/lib ------------------------
cp "$TP"/deps/lib/lib{mlspp,bytes,hpke,tls_syntax}.a "$TP/dave-dist/lib/"

log "done:"
ls -l "$TP"/dave-dist/lib/*.a | awk '{printf "    %-40s %s\n", $NF, $5}'
log "now run: make release"
