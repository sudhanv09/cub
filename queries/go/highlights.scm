; Adapted from tree-sitter-go queries/highlights.scm
; (MIT License, Copyright (c) 2014 Max Brunsfeld).

(comment) @comment
[
  (interpreted_string_literal)
  (raw_string_literal)
  (rune_literal)
] @string
(escape_sequence) @escape
[
  (int_literal)
  (float_literal)
  (imaginary_literal)
] @number
[
  (true)
  (false)
  (nil)
  (iota)
] @constant

; Keywords
[
  "break" "case" "chan" "const" "continue" "default" "defer" "else"
  "fallthrough" "for" "func" "go" "goto" "if" "import" "interface"
  "map" "package" "range" "return" "select" "struct" "switch"
  "type" "var"
] @keyword

; Operators
[
  "--" "-" "-=" ":=" "!" "!=" "..." "*" "*=" "/" "/=" "&" "&&"
  "&=" "%" "%=" "^" "^=" "+" "++" "+=" "<-" "<" "<<" "<<=" "<="
  "=" "==" ">" ">=" ">>" ">>=" "|" "|=" "||" "~"
] @operator

; Punctuation
[
  "(" ")" "[" "]" "{" "}" "," "." ";" ":"
] @punctuation

; Types and fields
(type_identifier) @type
(field_identifier) @property
(package_identifier) @module
(label_name) @label

; Parameters
(parameter_declaration
  name: (identifier) @parameter)
(variadic_parameter_declaration
  name: (identifier) @parameter)

; Constants
(const_spec
  name: (identifier) @constant)

; Functions
(function_declaration
  name: (identifier) @function)
(method_declaration
  name: (field_identifier) @function)
(call_expression
  function: (identifier) @function)
(call_expression
  function: (selector_expression
    field: (field_identifier) @function))
(call_expression
  function: (identifier) @builtin
  (#any-of? @builtin
    "append" "cap" "close" "complex" "copy" "delete" "imag" "len" "make"
    "new" "panic" "print" "println" "real" "recover"))
