#!/bin/sh
# Builds the libraries cub links statically; then `c3c build` builds cub. What is up to date is
# left alone, so rerunning is cheap.
#
#   scripts/build.sh                   all of them
#   scripts/build.sh luajit            vendor/luajit/src/libluajit.a
#   scripts/build.sh grammars          vendor/grammars/libgrammars.a
#   scripts/build.sh ghostty           vendor/ghostty: the prebuilt library from cub's releases, or
#                                      built here when there is none
#   scripts/build.sh ghostty --source  always built here; needs Zig 0.17 (in PATH, or ZIG=/path/to/zig)
#   scripts/build.sh ghostty --pack    built here and packed into build/ for a release (ghostty.yml)
#
# A new version of libghostty-vt: change the version and the two checksums below it (SHA256SUMS next
# to the tarballs), run the "ghostty" workflow, and put the checksum it prints into prebuilt_sha.
set -e
ghostty_version=1.1.0
source_sha=e6bc7f1299b57c74c61fbf8d8a05cc102974d0a848731dae568bb7a362eee570
deps_sha=a4165a3ad16193a0740eb77d1b1379d43cfd90f42d42a89bf74ce21794eb5ac8
prebuilt_sha= # of the x86_64 archive; empty: not published yet
repository=sudhanv09/cub

cd "$(dirname "$0")/.."
root=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

build_luajit() {
  # -fPIC: the library is linked into a position-independent executable.
  make -C vendor/luajit/src BUILDMODE=static XCFLAGS="-fPIC -DLUAJIT_ENABLE_CHECKHOOK" libluajit.a
}

# The tree-sitter grammars compiled into cub. All other grammars: pkgs/treesit/init.lua.
build_grammars() {
  lib=vendor/grammars/libgrammars.a
  [ -e $lib ] && [ -z "$(find vendor/grammars scripts/build.sh -newer $lib -name '*.[chs]*' -type f)" ] && return
  mkdir "$tmp/grammars"
  for src in vendor/grammars/*/src; do
    grammar=$(basename "$(dirname "$src")")
    for file in parser scanner; do
      [ -f "$src/$file.c" ] || continue
      # Hidden: cub exports its symbols for LuaJIT, and a grammar loaded at run time would
      # otherwise call the scanner of the compiled one with the same name.
      "${CC:-cc}" -c -O2 -fPIC -fvisibility=hidden -I"$src" "$src/$file.c" -o "$tmp/grammars/${grammar}_$file.o"
    done
  done
  ar rcs "$tmp/libgrammars.a" "$tmp"/grammars/*.o
  mv -f "$tmp/libgrammars.a" $lib
}

fetch() { # url sha256 file
  curl -fsSL -o "$3" "$1"
  echo "$2  $3" | sha256sum -c - > /dev/null
}

install_ghostty() { # a directory with include, lib and licenses
  mkdir -p vendor/ghostty
  rm -rf vendor/ghostty/include vendor/ghostty/lib vendor/ghostty/licenses
  mv "$1/include" "$1/lib" "$1/licenses" vendor/ghostty/
}

# libghostty-vt, the terminal emulation, with its headers and licenses.
build_ghostty() { # "", --source or --pack
  arch=$(uname -m)
  name=libghostty-vt-$ghostty_version-$arch-linux
  if [ -z "$1" ]; then
    [ "$(cat vendor/ghostty/lib/version 2>/dev/null)" = "$ghostty_version" ] && return
    if [ "$arch" = x86_64 ] && [ -n "$prebuilt_sha" ]; then
      fetch "https://github.com/$repository/releases/download/ghostty-vt-$ghostty_version/$name.tar.gz" \
        "$prebuilt_sha" "$tmp/lib.tar.gz"
      tar -xzf "$tmp/lib.tar.gz" -C "$tmp"
      install_ghostty "$tmp/$name"
      return
    fi
  fi

  zig=${ZIG:-zig}
  case "$("$zig" version 2>/dev/null)" in
    0.17.*) ;;
    *)
      echo "libghostty-vt $ghostty_version is built with Zig 0.17 (https://ziglang.org/download/): put it in PATH or set ZIG" >&2
      exit 1 ;;
  esac

  base=https://release.files.ghostty.org/libghostty-vt/$ghostty_version
  fetch "$base/libghostty-vt-$ghostty_version.tar.gz" "$source_sha" "$tmp/source.tar.gz"
  fetch "$base/libghostty-vt-$ghostty_version-deps.tar.gz" "$deps_sha" "$tmp/deps.tar.gz"
  tar -xzf "$tmp/source.tar.gz" -C "$tmp"
  tar -xzf "$tmp/deps.tar.gz" -C "$tmp"
  src=$tmp/libghostty-vt-$ghostty_version
  deps=$src-deps

  # glibc 2.34 is what cub's own download needs.
  (cd "$src" && ZIG_GLOBAL_CACHE_DIR="$tmp/cache" "$zig" build --system "$deps" -Doptimize=ReleaseFast -Dcpu=baseline \
    -Dtarget="$arch-linux-gnu.2.34" -Dstrip=true --prefix "$tmp/out")

  out=$tmp/$name
  mkdir -p "$out/lib" "$out/licenses"
  mv "$tmp/out/include" "$out/include"
  mv "$tmp/out/lib/libghostty-vt.a" "$out/lib/"
  echo "$ghostty_version" > "$out/lib/version"
  cp "$src/LICENSE" "$out/licenses/ghostty"
  cp "$src/pkg/simdutf/vendor/LICENSE-MIT" "$out/licenses/simdutf"
  for file in "$deps"/*/LICENSE*; do
    package=$(basename "$(dirname "$file")")
    case "$package" in
      aro-*) continue ;; # only runs during the build
      uucode-*) as=uucode ;;
      translate_c-*) as=translate_c ;;
      N-V-__8AAGmZ*) as=highway ;;
      N-V-__8AAP5J*) as=wuffs ;;
      *) as=$package ;;
    esac
    cat "$file" >> "$out/licenses/$as"
  done

  if [ "$1" = --pack ]; then
    mkdir -p build
    tar -C "$tmp" -czf "build/$name.tar.gz" "$name"
    sha256sum "build/$name.tar.gz"
  else
    install_ghostty "$out"
  fi
}

case "${1:-all} ${2:-}" in
  "all ") build_luajit; build_grammars; build_ghostty "" ;;
  "luajit ") build_luajit ;;
  "grammars ") build_grammars ;;
  "ghostty " | "ghostty --source" | "ghostty --pack") build_ghostty "${2:-}" ;;
  *) sed -n '2,11s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
