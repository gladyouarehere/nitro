(comment) @comment

[
  "break" "case" "const" "continue" "default" "do" "else" "enum"
  "extern" "for" "goto" "if" "inline" "return" "sizeof" "static"
  "struct" "switch" "typedef" "union" "volatile" "while"
] @keyword

(preproc_directive) @keyword
(preproc_function_def name: (identifier) @function.special)

[
  (string_literal) (system_lib_string) (char_literal)
] @string

(number_literal) @number
(null) @constant

(type_identifier) @type
(primitive_type) @type
(sized_type_specifier) @type

(call_expression function: (identifier) @function)
(call_expression function: (field_expression field: (field_identifier) @function))
(function_declarator declarator: (identifier) @function)

