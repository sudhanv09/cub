; Adapted from tree-sitter-c queries/highlights.scm
; (MIT License, Copyright (c) 2014 Max Brunsfeld).

(comment) @comment
(string_literal) @string
(system_lib_string) @string
(char_literal) @string
(escape_sequence) @escape
(number_literal) @number
[
  (null)
  (true)
  (false)
] @constant

; Keywords
[
  "break" "case" "const" "continue" "default" "do" "else" "enum"
  "extern" "for" "if" "inline" "return" "sizeof" "static" "struct"
  "switch" "typedef" "union" "volatile" "while"
  "#define" "#elif" "#else" "#endif" "#if" "#ifdef" "#ifndef" "#include"
] @keyword
(preproc_directive) @keyword

; Operators and punctuation
[
  "--" "-" "-=" "->" "=" "!=" "*" "&" "&&" "+" "++" "+="
  "<" "==" ">" "||"
] @operator
[
  "." ";" "," "(" ")" "[" "]" "{" "}"
] @punctuation

; Types
(primitive_type) @type
(type_identifier) @type
(sized_type_specifier) @type

; Fields
(field_identifier) @property
(statement_identifier) @label

; Uppercase constants
((identifier) @constant
  (#lua-match? @constant "^[A-Z][A-Z_0-9]*$"))

; Parameters
(parameter_declaration
  declarator: (identifier) @parameter)

; Function names
(function_declarator
  declarator: (identifier) @function)
(call_expression
  function: (identifier) @function)
(call_expression
  function: (field_expression
    field: (field_identifier) @function))
(preproc_function_def
  name: (identifier) @function)
