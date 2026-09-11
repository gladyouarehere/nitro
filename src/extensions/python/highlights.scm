; Predicate-free Python highlights for nitro's compact token palette.

(decorator) @function
(decorator (identifier) @function)

(call function: (attribute attribute: (identifier) @function.method))
(call function: (identifier) @function)

(function_definition name: (identifier) @function)
(class_definition name: (identifier) @type)
(type (identifier) @type)

[
  (none)
  (true)
  (false)
] @constant.builtin

[
  (integer)
  (float)
] @number

(comment) @comment
(string) @string

[
  "as"
  "assert"
  "async"
  "await"
  "break"
  "class"
  "continue"
  "def"
  "del"
  "elif"
  "else"
  "except"
  "exec"
  "finally"
  "for"
  "from"
  "global"
  "if"
  "import"
  "lambda"
  "nonlocal"
  "pass"
  "print"
  "raise"
  "return"
  "try"
  "while"
  "with"
  "yield"
  "match"
  "case"
] @keyword
