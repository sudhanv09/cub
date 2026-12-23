; Adapted from tree-sitter-markdown queries/highlights.scm
; (MIT License, Copyright (c) 2021 Matthias Deiml).
; Upstream notes the original query came from nvim-treesitter/nvim-treesitter.

[
  (atx_h1_marker)
  (atx_h2_marker)
  (atx_h3_marker)
  (atx_h4_marker)
  (atx_h5_marker)
  (atx_h6_marker)
  (setext_h1_underline)
  (setext_h2_underline)
  (fenced_code_block_delimiter)
  (block_continuation)
  (block_quote_marker)
  (list_marker_plus)
  (list_marker_minus)
  (list_marker_star)
  (list_marker_dot)
  (list_marker_parenthesis)
  (thematic_break)
] @punctuation

(backslash_escape) @escape
(entity_reference) @escape
(numeric_character_reference) @escape

(link_destination) @string
(link_title) @string
(link_label) @label
(html_block) @tag

(indented_code_block) @code
(fenced_code_block
  info_string: (info_string) @attribute)
(fenced_code_block
  (code_fence_content) @code)

(atx_heading
  heading_content: (inline) @heading)
(setext_heading
  heading_content: (paragraph) @heading)
