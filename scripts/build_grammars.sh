#!/bin/sh
# Fetches and builds tree-sitter grammars for cub.
#
# Output: ${XDG_DATA_HOME:-$HOME/.local/share}/cub/grammars/libtree-sitter-<lang>.so
# With no arguments it builds c3, markdown and markdown-inline. Other supported
# languages can be named as arguments: lua c json toml yaml python rust go.
# Existing outputs are left alone, so rerunning is cheap.
set -e

usage() {
  echo "usage: $0 [c3|markdown|markdown-inline|lua|c|json|toml|yaml|python|rust|go ...]" >&2
}

if ! command -v git >/dev/null 2>&1; then
  echo "build_grammars.sh: git is required to fetch grammar sources" >&2
  exit 1
fi
cc=${CC:-cc}
if ! command -v "$cc" >/dev/null 2>&1; then
  echo "build_grammars.sh: C compiler '$cc' is required (set CC to choose one)" >&2
  exit 1
fi

if [ "$#" -eq 0 ]; then
  set -- c3 markdown markdown-inline
fi

outdir="${XDG_DATA_HOME:-$HOME/.local/share}/cub/grammars"
mkdir -p "$outdir"

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/cub-grammars.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM

fetch_source() { # url commit dest
  url=$1
  commit=$2
  dest=$3
  [ -d "$dest/.git" ] && return 0
  git init -q "$dest"
  git -C "$dest" remote add origin "$url"
  # Fetch just the pinned commit when the server allows it; tags and older
  # servers fall back to fetching the repository history.
  if ! git -C "$dest" fetch -q --depth 1 origin "$commit" 2>/dev/null; then
    git -C "$dest" fetch -q origin
    git -C "$dest" checkout -q --detach "$commit"
  else
    git -C "$dest" checkout -q --detach FETCH_HEAD
  fi
}

build_one() { # lang url commit subdir
  lang=$1
  url=$2
  commit=$3
  subdir=$4
  out="$outdir/libtree-sitter-$lang.so"
  if [ -e "$out" ]; then
    echo "build_grammars.sh: $lang already built at $out"
    return 0
  fi

  key=$(basename "$url" .git)
  src="$tmpdir/$key"
  fetch_source "$url" "$commit" "$src"
  dir="$src/$subdir"
  [ -d "$dir/src" ] || {
    echo "build_grammars.sh: $lang: $dir/src is missing at $commit" >&2
    exit 1
  }
  [ -f "$dir/src/parser.c" ] || {
    echo "build_grammars.sh: $lang: $dir/src/parser.c is missing at $commit" >&2
    exit 1
  }

  echo "build_grammars.sh: building $lang at $commit"
  set -- "$cc" -shared -fPIC -O2 -I"$dir/src" "$dir/src/parser.c"
  if [ -f "$dir/src/scanner.c" ]; then
    set -- "$@" "$dir/src/scanner.c"
  fi
  set -- "$@" -o "$tmpdir/$lang.so"
  "$@"
  mv -f "$tmpdir/$lang.so" "$out"
  echo "build_grammars.sh: installed $out"
}

for lang in "$@"; do
  case "$lang" in
    c3)
      build_one c3 https://github.com/c3lang/tree-sitter-c3.git \
        c2545c2817e5c43a2caf1a7c455ce86737eb3959 . ;;
    markdown|markdown-inline)
      subdir=tree-sitter-markdown
      [ "$lang" = markdown-inline ] && subdir=tree-sitter-markdown-inline
      build_one "$lang" https://github.com/tree-sitter-grammars/tree-sitter-markdown.git \
        41ff24a6c775492c543b09228aeb98d1cd2b3a0f "$subdir" ;;
    lua)
      build_one lua https://github.com/tree-sitter-grammars/tree-sitter-lua.git \
        10fe0054734eec83049514ea2e718b2a56acd0c9 . ;;
    c)
      build_one c https://github.com/tree-sitter/tree-sitter-c.git \
        b780e47fc780ddc8da13afa35a3f4ed5c157823d . ;;
    json)
      build_one json https://github.com/tree-sitter/tree-sitter-json.git \
        ee35a6ebefcef0c5c416c0d1ccec7370cfca5a24 . ;;
    toml)
      build_one toml https://github.com/tree-sitter-grammars/tree-sitter-toml.git \
        64b56832c2cffe41758f28e05c756a3a98d16f41 . ;;
    yaml)
      build_one yaml https://github.com/tree-sitter-grammars/tree-sitter-yaml.git \
        7708026449bed86239b1cd5bce6e3c34dbca6415 . ;;
    python)
      build_one python https://github.com/tree-sitter/tree-sitter-python.git \
        293fdc02038ee2bf0e2e206711b69c90ac0d413f . ;;
    rust)
      build_one rust https://github.com/tree-sitter/tree-sitter-rust.git \
        77a3747266f4d621d0757825e6b11edcbf991ca5 . ;;
    go)
      build_one go https://github.com/tree-sitter/tree-sitter-go.git \
        1547678a9da59885853f5f5cc8a99cc203fa2e2c . ;;
    *)
      echo "build_grammars.sh: unknown language '$lang'" >&2
      usage
      exit 2 ;;
  esac
done
