; Adapted from tree-sitter-lua queries/highlights.scm
; (MIT License, Copyright (c) 2021 Munif Tanjim).

; General literals and comments
(comment) @comment
(hash_bang_line) @comment
(string) @string
(escape_sequence) @escape
(number) @number

; Keywords
[
  "and" "do" "else" "elseif" "end" "for" "function"
  "goto" "if" "in" "local" "not" "or" "repeat" "return"
  "then" "until" "while"
] @keyword

; Operators
[
  "+" "-" "*" "/" "%" "^" "#" "==" "~=" "<=" ">="
  "<" ">" "=" "&" "~" "|" "<<" ">>" "//" ".."
] @operator

; Punctuation
[
  ";" ":" "," "." "(" ")" "[" "]" "{" "}"
] @punctuation

(label_statement) @label
(break_statement) @keyword
(vararg_expression) @constant

; Fields
(field name: (identifier) @property)
(dot_index_expression field: (identifier) @property)

; Constants and builtins
((identifier) @constant
  (#lua-match? @constant "^[A-Z][A-Z_0-9]*$"))
(nil) @constant
[(false) (true)] @constant
((identifier) @builtin
  (#eq? @builtin "self"))

; Parameters
(parameters (identifier) @parameter)

; Attributes
(variable_list (attribute (identifier) @attribute))

; Function declarations
(function_declaration
  name: (identifier) @function)
(function_declaration
  name: (dot_index_expression
    field: (identifier) @function))
(function_declaration
  name: (method_index_expression
    method: (identifier) @function))
(assignment_statement
  (variable_list .
    name: [
      (identifier) @function
      (dot_index_expression
        field: (identifier) @function)
    ])
  (expression_list .
    value: (function_definition)))
(table_constructor
  (field
    name: (identifier) @function
    value: (function_definition)))

; Function calls
(function_call
  name: (identifier) @function)
(function_call
  name: (dot_index_expression
    field: (identifier) @function))
(function_call
  name: (method_index_expression
    method: (identifier) @function))
(function_call
  name: (identifier) @builtin
  (#any-of? @builtin
    "assert" "collectgarbage" "dofile" "error" "getfenv" "getmetatable"
    "ipairs" "load" "loadfile" "loadstring" "module" "next" "pairs"
    "pcall" "print" "rawequal" "rawget" "rawset" "require" "select"
    "setfenv" "setmetatable" "tonumber" "tostring" "type" "unpack"
    "xpcall"))
