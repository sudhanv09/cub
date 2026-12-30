#!/bin/sh
# Builds the download of a release from a fresh copy of the repository: cub-linux-x86_64.tar.gz.
# Needs c3c in PATH and the libraries named in the README.
set -e
cd "$(dirname "$0")/.."
name=cub-linux-x86_64
mkdir -p lib # c3c wants it; it is empty and so not in the repository
scripts/build.sh
c3c build
./build/cub --batch test/lua/test_abi.lua
rm -rf "build/$name"
mkdir -p "build/$name"
strip -o "build/$name/cub" build/cub
cp LICENSE "build/$name/"
cp -r share "build/$name/" # desktop entry and icons, laid out as in ~/.local/share
cp vendor/luajit/COPYRIGHT "build/$name/LICENSE.luajit"
cp vendor/tree-sitter/LICENSE "build/$name/LICENSE.tree-sitter"
for license in vendor/grammars/*/LICENSE; do
  echo "$(basename "$(dirname "$license")"):"
  cat "$license"
  echo
done > "build/$name/LICENSE.grammars"
for license in vendor/ghostty/licenses/*; do
  echo "$(basename "$license"):"
  cat "$license"
  echo
done > "build/$name/LICENSE.ghostty"
"build/$name/cub" --batch test/lua/test_abi.lua # stripping must not lose what LuaJIT looks up by name
tar -C build -czf "$name.tar.gz" "$name"
sha256sum "$name.tar.gz" > "$name.tar.gz.sha256"
