; From tree-sitter-markdown v0.5.4 queries/injections.scm
; (MIT License, Copyright (c) 2021 Matthias Deiml).

(fenced_code_block
  (info_string
    (language) @injection.language)
  (code_fence_content) @injection.content)

((inline) @injection.content
  (#set! injection.language "markdown_inline"))
