(comment) @comment
(string) @string
(escape_sequence) @escape
[
  (integer)
  (float)
] @number
[
  (true)
  (false)
  (none)
  (ellipsis)
] @constant

; Keywords
[
  "and" "as" "assert" "async" "await" "break" "case" "class" "continue"
  "def" "del" "elif" "else" "except" "finally" "for" "from" "global"
  "if" "import" "in" "is" "lambda" "match" "nonlocal" "not" "or" "pass"
  "raise" "return" "try" "while" "with" "yield"
] @keyword

; Operators
[
  "+" "-" "*" "/" "//" "%" "**" "==" "!=" "<" ">" "<=" ">="
  "=" "+=" "-=" "*=" "/=" "//=" "%=" "**=" "&" "|" "^" "~" "<<"
  ">>" "->" ":=" "@"
] @operator

; Punctuation
[
  "(" ")" "[" "]" "{" "}" ":" "," "." ";"
] @punctuation

; Types and classes
(class_definition name: (identifier) @type)
(type) @type

; Functions
(function_definition
  name: (identifier) @function)
(decorated_definition
  definition: (function_definition
    name: (identifier) @function))
(call
  function: (identifier) @function)
(call
  function: (attribute
    attribute: (identifier) @function))
(call
  function: (identifier) @builtin
  (#any-of? @builtin
    "abs" "all" "any" "ascii" "bin" "bool" "bytearray" "bytes" "callable"
    "chr" "classmethod" "compile" "complex" "delattr" "dict" "dir" "divmod"
    "enumerate" "eval" "exec" "filter" "float" "format" "frozenset" "getattr"
    "globals" "hasattr" "hash" "help" "hex" "id" "input" "int" "isinstance"
    "issubclass" "iter" "len" "list" "locals" "map" "max" "memoryview" "min"
    "next" "object" "oct" "open" "ord" "pow" "print" "property" "range" "repr"
    "reversed" "round" "set" "setattr" "slice" "sorted" "staticmethod" "str"
    "sum" "super" "tuple" "type" "vars" "zip"))

; Parameters
(parameters (identifier) @parameter)
(parameters (typed_parameter (identifier) @parameter))
(parameters (default_parameter name: (identifier) @parameter))
(parameters (typed_default_parameter name: (identifier) @parameter))

; Fields and attributes
(attribute attribute: (identifier) @property)
(keyword_argument name: (identifier) @property)

; Decorators
(decorator (identifier) @attribute)
(decorator (call function: (identifier) @attribute))

; Imports
(import_statement name: (dotted_name) @module)
(import_from_statement module_name: (dotted_name) @module)
