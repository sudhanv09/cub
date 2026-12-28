#!/bin/sh
# Builds the tree-sitter grammars compiled into cub as vendor/grammars/libgrammars.a. Idempotent:
# only runs the compiler when a source is newer. All other grammars: pkgs/treesit/init.lua.
set -e
cd "$(dirname "$0")/../vendor/grammars"
lib=libgrammars.a
[ -e $lib ] && [ -z "$(find . ../../scripts/build_grammars.sh -newer $lib -name '*.[chs]*' -type f)" ] && exit 0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for src in */src; do
  for file in parser scanner; do
    [ -f "$src/$file.c" ] || continue
    # Hidden: cub exports its symbols for LuaJIT, and a grammar loaded at run time would
    # otherwise call the scanner of the compiled one with the same name.
    "${CC:-cc}" -c -O2 -fPIC -fvisibility=hidden -I"$src" "$src/$file.c" -o "$tmp/${src%/src}_$file.o"
  done
done
ar rcs "$tmp/$lib" "$tmp"/*.o
mv -f "$tmp/$lib" $lib
