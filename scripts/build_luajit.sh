#!/bin/sh
# Builds the vendored LuaJIT as vendor/luajit/src/libluajit.a. Idempotent:
# make only rebuilds what changed, so rerunning is cheap.
set -e
dir="$(cd "$(dirname "$0")/.." && pwd)/vendor/luajit"
# -fPIC: the library is linked into a position-independent executable.
make -C "$dir/src" BUILDMODE=static XCFLAGS="-fPIC -DLUAJIT_ENABLE_CHECKHOOK" libluajit.a "$@"
