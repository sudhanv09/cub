; Adapted from tree-sitter-c3 queries/highlights.scm
; (MIT License, Copyright (c) 2024 Christian Buttner).

; Comments
[
  (line_comment)
  (block_comment)
] @comment
(doc_comment) @doc_comment

; Literals
(string_literal) @string
(raw_string_literal) @string
(escape_sequence) @escape
(integer_literal) @number
(real_literal) @number
(bytes_literal) @number
(char_literal) @string

; Keywords
[
  "alias" "asm" "attrdef" "attrmacro" "catch" "defer" "try" "var"
  "assert" "case" "default" "else" "if" "nextcase" "switch"
  "break" "continue" "do" "for" "foreach" "foreach_r" "while"
  "fn" "macro" "return" "import" "module"
  "bitstruct" "enum" "excuse" "faultdef" "faultset" "interface"
  "struct" "typedef" "distinct" "union" "constdef" "constset" "cenum"
  "const" "extern" "inline" "static" "tlocal"
] @keyword

[
  "$assert" "$case" "$default" "$defined" "$echo" "$else" "$embed"
  "$endfor" "$endforeach" "$endif" "$endswitch" "$eval" "$error" "$exec"
  "$expand" "$feature" "$feat" "$for" "$foreach" "$if" "$include"
  "$reflect" "$stringify" "$switch" "$Typefrom" "$Typeof" "$vaarg"
] @keyword

; Operators
[
  "&" "!" "~" "|" "^" "=" ">" "/" "." "<" "-" "%" "+" "?" "*"
  "&&" "!!" "&=" "|=" "^=" "/=" ".." "?:" "==" ">=" "=>" "<=" "-="
  "--" "%=" "*=" "!=" "||" "+=" "++" "??" "<<" ">>" "..." "<<="
  ">>=" "&&&" "+++" "|||" "???" "+++="
] @operator

; Punctuation
[
  "(" ")" "[" "]" "{" "}" "[<" ">]" ";" "," ":" "::"
] @punctuation

(range_expr ":" @operator)
(foreach_cond ":" @operator)
(ct_foreach_cond ":" @operator)

; Constants
(const_ident) @constant
(builtin_const) @constant
(builtin) @constant
[
  "true" "false"
] @constant
"null" @constant

; Plain fields
(field_expr
  field: (access_ident
    (ident) @property))
(struct_member_declaration (ident) @property)
(struct_member_declaration
  (identifier_list
    (ident) @property))
(bitstruct_member_declaration (ident) @property)

; Labels
(label) @label
(label_target) @label

; Modules
(module_resolution (ident) @module)
(module_declaration (path_ident (ident) @module))
(import_path (path_ident (ident) @module))

; Attributes
(attribute name: (at_ident) @attribute)
(at_type_ident) @attribute
(call_inline_attributes (at_ident) @attribute)
(type_suffix (at_ident) @attribute)
(asm_block_stmt (at_ident) @attribute)
(doc_comment_contract name: (_) @attribute)

; Types
(type_ident) @type
(ct_type_ident) @type
(base_type_name) @type

; Parameters
(param name: (_) @parameter)
(trailing_block_param (at_ident) @parameter)
(call_arg name: (_) @parameter)
(enum_param (ident) @parameter)
(doc_comment_contract parameter: [
  (ident)
  (ct_ident)
  (hash_ident)
] @parameter)

; Type property
(type_access_expr
  (access_ident
    (ident) @builtin))

; Function declarations
(func_header name: (_) @function)
(func_header method_type: (_) name: (_) @function)
(macro_header name: (_) @function)
(macro_header method_type: (_) name: (_) @function)

; Function calls
(call_expr
  function: (ident_expr [
    (ident)
    (at_ident)
  ] @function))
(call_expr
  function: (trailing_generic_expr
    argument: (ident_expr [
      (ident)
      (at_ident)
    ] @function)))
(call_expr
  function: (field_expr
    field: (access_ident [
      (ident)
      (at_ident)
    ] @function)))
(call_expr
  function: (type_access_expr
    field: (access_ident [
      (ident)
      (at_ident)
    ] @function)))
(call_expr
  function: (builtin) @builtin)

; Asm
(asm_instr [
  (ident)
  "int"
] @builtin)
(asm_expr [
  (ct_ident)
  (ct_const_ident)
] @builtin)
