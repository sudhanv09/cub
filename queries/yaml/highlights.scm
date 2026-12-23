; Adapted from tree-sitter-yaml queries/highlights.scm
; (MIT License, Copyright (c) 2024 tree-sitter-grammars contributors;
;  Copyright (c) 2019-2021 Ika).

(comment) @comment

(boolean_scalar) @constant
(null_scalar) @constant

[
  (double_quote_scalar)
  (single_quote_scalar)
  (block_scalar)
  (string_scalar)
] @string

(escape_sequence) @escape

[
  (integer_scalar)
  (float_scalar)
] @number

[
  (anchor_name)
  (alias_name)
] @label

(tag) @type

[
  (yaml_directive)
  (tag_directive)
  (reserved_directive)
] @attribute

(block_mapping_pair
  key: (flow_node [
    (double_quote_scalar)
    (single_quote_scalar)
  ] @property))
(block_mapping_pair
  key: (flow_node
    (plain_scalar
      (string_scalar) @property)))
(flow_mapping
  (_
    key: (flow_node [
      (double_quote_scalar)
      (single_quote_scalar)
    ] @property)))
(flow_mapping
  (_
    key: (flow_node
      (plain_scalar
        (string_scalar) @property))))

[
  "," "-" ":" ">" "?" "|"
] @punctuation
[
  "[" "]" "{" "}"
] @punctuation
[
  "*" "&" "---" "..."
] @punctuation
