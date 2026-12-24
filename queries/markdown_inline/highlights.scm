; Adapted from tree-sitter-markdown-inline queries/highlights.scm
; (MIT License, Copyright (c) 2021 Matthias Deiml).
; Upstream notes the original query came from nvim-treesitter/nvim-treesitter.

[
  (emphasis_delimiter)
  (code_span_delimiter)
  (latex_span_delimiter)
  "!" "[" "]" "(" ")" "<" ">"
] @punctuation

(backslash_escape) @escape
(hard_line_break) @escape
(entity_reference) @escape
(numeric_character_reference) @escape

(link_text) @link
(link_destination) @string
(uri_autolink) @string
(email_autolink) @string
(link_title) @string
(link_label) @label
(html_tag) @tag

(emphasis) @emphasis
(strong_emphasis) @strong
(strikethrough) @emphasis
(code_span) @code
