Tree-sitter grammars compiled into cub (`scripts/build_grammars.sh`). Each folder has `src/` and the licence of its
repository at this commit, without `grammar.json` and `node-types.json`:

| Folder | From | Commit |
| :--- | :--- | :--- |
| `json` | https://github.com/tree-sitter/tree-sitter-json | `ee35a6ebefcef0c5c416c0d1ccec7370cfca5a24` |
| `lua` | https://github.com/tree-sitter-grammars/tree-sitter-lua | `10fe0054734eec83049514ea2e718b2a56acd0c9` |
| `markdown`, `markdown_inline` | https://github.com/tree-sitter-grammars/tree-sitter-markdown | `41ff24a6c775492c543b09228aeb98d1cd2b3a0f` |
| `toml` | https://github.com/tree-sitter-grammars/tree-sitter-toml | `64b56832c2cffe41758f28e05c756a3a98d16f41` |
| `yaml` | https://github.com/tree-sitter-grammars/tree-sitter-yaml | `7708026449bed86239b1cd5bce6e3c34dbca6415` |

To add one: its folder here, a line in `TS_BUILTIN_GRAMMARS` (`src/treesit.c3`) and its query in `queries/`.
