(comment) @comment

[
  "break" "case" "const" "continue" "default" "do" "else" "enum"
  "extern" "for" "goto" "if" "inline" "return" "sizeof" "static"
  "struct" "switch" "typedef" "union" "volatile" "while"
] @keyword

; Capture complete grammar-owned qualifiers/storage classes, including modern
; C spellings such as restrict, _Atomic, _Noreturn and thread_local.
[(storage_class_specifier) (type_qualifier)] @keyword
[
  "alignas" "_Alignas" "alignof" "_Alignof" "_Generic"
] @keyword

; Standard directives are anonymous tokens, not preproc_directive nodes.
[
  "#include" "#define" "#if" "#ifdef" "#ifndef" "#else" "#elif"
  "#elifdef" "#elifndef" "#endif" "defined"
] @keyword
(preproc_directive) @keyword
(preproc_def name: (identifier) @constant)
(preproc_function_def name: (identifier) @function.special)

[
  (string_literal) (system_lib_string) (char_literal)
] @string

(number_literal) @number
(null) @constant
[(true) (false)] @constant
(enumerator name: (identifier) @constant)

(type_identifier) @type
(primitive_type) @type
(sized_type_specifier) @type

(call_expression function: (identifier) @function)
(call_expression function: (field_expression field: (field_identifier) @function))
(function_declarator declarator: (identifier) @function)
