; Comments
[
  (line_comment)
  (block_comment)
] @comment
(doc_comment) @doc_comment

; Literals
(string_literal) @string
(raw_string_literal) @string
(char_literal) @string
(escape_sequence) @escape
[
  (integer_literal)
  (float_literal)
] @number
(boolean_literal) @constant

; Keywords
[
  "as" "async" "await" "break" "const" "continue" "dyn" "else"
  "default" "enum" "extern" "fn" "for" "if" "impl" "in" "let" "loop" "match"
  "mod" "move" "pub" "ref" "return" "static" "struct" "trait"
  "type" "unsafe" "use" "where" "while"
] @keyword
(self) @builtin
(super) @builtin
(crate) @module
(mutable_specifier) @keyword

; Operators
[
  "+" "-" "*" "/" "%" "==" "!=" "<" ">" "<=" ">=" "=" "+=" "-="
  "*=" "/=" "%=" "&" "|" "^" "!" "<<" ">>" "->" "=>" ".."
  "..=" "&&" "||"
] @operator

; Punctuation
[
  "(" ")" "[" "]" "{" "}" ":" "," "." ";" "::"
] @punctuation

; Types
(type_identifier) @type
(primitive_type) @type

; Fields
(field_identifier) @property
(field_declaration
  name: (field_identifier) @property)
(field_expression
  field: (field_identifier) @property)
(field_initializer
  field: (field_identifier) @property)

; Labels
(label) @label

; Modules
(mod_item name: (identifier) @module)
(use_declaration argument: (_) @module)
(extern_crate_declaration name: (identifier) @module)

; Attributes
(attribute_item) @attribute
(inner_attribute_item) @attribute

; Constants
(const_item name: (identifier) @constant)
(static_item name: (identifier) @constant)
((identifier) @constant
  (#lua-match? @constant "^[A-Z][A-Z_0-9]*$"))

; Parameters
(parameter pattern: (identifier) @parameter)
(self_parameter) @parameter
(closure_parameters (identifier) @parameter)

; Functions
(function_item name: (identifier) @function)
(function_signature_item name: (identifier) @function)
(call_expression function: (identifier) @function)
(macro_invocation macro: (identifier) @function)
