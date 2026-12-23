(comment) @comment
(string) @string
(quoted_key) @string
(escape_sequence) @escape
[
  (integer)
  (float)
] @number
(boolean) @constant
[
  (offset_date_time)
  (local_date_time)
  (local_date)
  (local_time)
] @constant

(table (bare_key) @module)
(table (quoted_key) @module)
(table (dotted_key) @module)
(table_array_element (bare_key) @module)
(table_array_element (quoted_key) @module)

(pair (bare_key) @property)
(pair (quoted_key) @property)
(pair (dotted_key) @property)
(dotted_key (bare_key) @property)
(dotted_key (quoted_key) @property)

[
  "="
] @operator
[
  "[" "]" "{" "}" "," "."
] @punctuation
