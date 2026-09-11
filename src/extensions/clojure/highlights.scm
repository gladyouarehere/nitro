;; Clojure/ClojureScript literals and reader syntax.
(num_lit) @number

[
  (char_lit)
  (str_lit)
  (regex_lit)
] @string

[
  (bool_lit)
  (nil_lit)
] @constant.builtin

(kwd_lit) @constant
(comment) @comment

[
  "'"
  "`"
  "~"
  "@"
  "~@"
] @operator
