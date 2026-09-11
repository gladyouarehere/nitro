;; Vendored tree-sitter highlights for Scheme (grammar: vendor/tree-sitter-scheme).
;; Written against the grammar's actual node types; unknown captures stay
;; unpainted by design (see kindForCapture).

(comment) @comment
(block_comment) @comment

(directive) @keyword

(quote) @keyword
(quasiquote) @keyword
(unquote) @keyword
(unquote_splicing) @keyword
(quasisyntax) @keyword
(syntax) @keyword
(unsyntax) @keyword
(unsyntax_splicing) @keyword

(string) @string
(character) @string
(escape_sequence) @string
(byte_vector) @string

(number) @number
(boolean) @constant
(keyword) @constant

;; R5RS/R6RS special forms and common Chez extensions. Call-position
;; inference is deliberately absent: the root captures above win, and
;; repainting every leading symbol as a function is noise.
((symbol) @keyword
 (#any-of? @keyword
   "define" "define-syntax" "define-values" "define-record" "define-property"
   "lambda" "λ" "case-lambda" "let" "let*" "letrec" "letrec*" "let-values"
   "let*-values" "let-syntax" "letrec-syntax" "fluid-let" "parameterize"
   "if" "cond" "case" "when" "unless" "and" "or" "do" "recur" "while"
   "quote" "quasiquote" "unquote" "unquote-splicing" "syntax" "quasisyntax"
   "unsyntax" "unsyntax-splicing" "set!" "delay" "delay-in-thread" "guard"
   "begin" "else" "=>" "block-comment" "record-case" "meta" "meta-cond"
   "module" "import" "export" "library" "eval-when" "include" "compile-time"
   "foreign-procedure" "extend-syntax" "define-abbrev" "profile" "trace"
   "trace-lambda" "trace-define" "trace-let" "untrace" "untrace-all"))
