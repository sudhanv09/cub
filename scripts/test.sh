#!/usr/bin/env bash
# Quick tests: scripts/test.sh runs the C3 tests and every Lua file, one per core.
# scripts/test.sh vcs org   only the Lua files with "vcs" or "org" in their name.
# `c3c test` is the complete, slower run: it checks Lua files for leaks too, and does all random rounds.
set -uo pipefail
cd "$(dirname "$0")/.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
export out CUB_TEST_QUICK=1

c3c build > "$out/build" 2>&1 || { cat "$out/build"; exit 1; }

run_one() {
  local name start=$EPOCHREALTIME
  name=$(basename "$1" .lua)
  timeout 120 ./build/cub --batch "$1" > "$out/$name" 2>&1 || { echo "$1" >> "$out/failed"; return; }
  echo "$(( (${EPOCHREALTIME/./} - ${start/./}) / 1000 )) $name" >> "$out/times"
}
export -f run_one

files=()
# The largest files first: they tend to take longest.
for file in $(ls -S test/lua/test_*.lua); do
  wanted=$(( $# == 0 ))
  for part in "$@"; do [[ $(basename "$file" .lua) == *"$part"* ]] && wanted=1; done
  (( wanted )) && files+=("$file")
done
(( ${#files[@]} )) || { echo "no Lua test matches: $*"; exit 1; }

c3=
if (( ! $# )); then
  c3c test > "$out/c3" 2>&1 &
  c3=$!
fi
printf '%s\0' "${files[@]}" | xargs -0 -P "$(nproc)" -I{} bash -c 'run_one "$1"' _ {}
bad=0
if [[ $c3 ]]; then
  if wait "$c3"; then
    grep 'Test Result' "$out/c3"
  else
    bad=1
    echo "FAIL c3c test"
    grep -v '\[PASS\]' "$out/c3" | tail -n 30
  fi
fi

# Some files measure milliseconds, which fails on a busy machine: what failed runs again, alone.
failed=0
if [[ -e $out/failed ]]; then
  mapfile -t again < "$out/failed"
  for file in "${again[@]}"; do
    name=$(basename "$file" .lua)
    first=$(head -n 1 "$out/$name" | cut -c1-200)
    if timeout 120 ./build/cub --batch "$file" > "$out/$name" 2>&1; then
      echo "passed only when run alone: $file ($first)"
    else
      failed=$(( failed + 1 ))
      echo "FAIL $file"
      head -n 20 "$out/$name"
    fi
  done
fi
echo "Lua: $(( ${#files[@]} - failed )) of ${#files[@]} passed; slowest: $(sort -rn "$out/times" 2>/dev/null | head -n 3 | awk '{printf "%s %.1fs  ", $2, $1 / 1000}')"
(( bad == 0 && failed == 0 ))
