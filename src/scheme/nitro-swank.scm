;; nitro-swank.scm — the in-Chez half of the editor's Scheme integration.
;;
;; The editor spawns `scheme -q` (or the configured interpreter) and writes
;; this file's text followed by protocol datums to the child's stdin. Each
;; protocol message is one s-expression:
;;
;;     (ping <id>)
;;     (eval <id> "<form text>")
;;     (expand <id> "<form text>")
;;     (complete <id> "<prefix>")
;;     (describe <id> "<symbol name>")
;;     (load <id> "<path>")
;;
;; Replies go to stdout, one s-expression per line; results carry the value
;; printed readably and any output the form wrote to current-output-port:
;;
;;     (pong <id>)
;;     (ok <id> "<value>" "<output>")
;;     (error <id> "<message>")
;;
;; All evaluation is guarded: an error replies and the loop continues. Only
;; a crash of Chez itself tears the connection down, and the editor restarts
;; the child on demand.

(import (chezscheme))

(define (nitro-emit . parts)
  (display "(")
  (display (car parts))
  (for-each (lambda (p) (display " ") (write p)) (cdr parts))
  (display ")")
  (newline))

(define (nitro-string-join sep lst)
  (call-with-string-output-port
    (lambda (p)
      (let loop ((l lst) (first #t))
        (unless (null? l)
          (unless first (display sep p))
          (display (car l) p)
          (loop (cdr l) #f))))))

(define (nitro-format-values values)
  (cond
    ((null? values) "<void>")
    ((null? (cdr values)) (format "~s" (car values)))
    (else (nitro-string-join "\n" (map (lambda (v) (format "~s" v)) values)))))

(define (nitro-eval-string text)
  (let* ((in (open-input-string text))
         (form (read in))
         (out (open-output-string)))
    (call-with-values
      (lambda ()
        (parameterize ((current-output-port out))
          (eval form)))
      (lambda values
        (list (nitro-format-values values) (get-output-string out))))))

(define (nitro-prefix? prefix s)
  (let ((n (string-length prefix)))
    (and (<= n (string-length s))
         (string=? prefix (substring s 0 n)))))

(define (nitro-complete prefix)
  (let loop ((syms (oblist)) (acc '()))
    (cond
      ((null? syms) acc)
      ((nitro-prefix? prefix (symbol->string (car syms)))
       (loop (cdr syms) (cons (car syms) acc)))
      (else (loop (cdr syms) acc)))))

(define nitro-env (interaction-environment))

(define (nitro-describe name)
  (let ((sym (string->symbol name)))
    (guard (c (#t (format "~a is unbound" name)))
      (let ((v (eval sym nitro-env)))
        (nitro-string-join "\n"
          (list
            (format "bound to: ~s" v)
            (format "type: ~a"
              (cond
                ((procedure? v) "procedure")
                ((pair? v) "pair")
                ((string? v) "string")
                ((vector? v) "vector")
                ((number? v) "number")
                ((symbol? v) "symbol")
                ((boolean? v) "boolean")
                (else "other"))))))))))

(define (nitro-error-message c)
  (if (message-condition? c)
      (let ((msg (condition-message c)) (irritants (condition-irritants c)))
        (if (null? irritants)
            msg
            (apply format (format "~a" msg) irritants)))
      (format "~s" c)))

;; Runs `thunk`, replying (ok id value output) on success or (error id
;; message) on any raised condition. The loop keeps running either way.
(define (nitro-guarded id thunk)
  (guard (c (#t (nitro-emit 'error id (nitro-error-message c))))
    (let ((r (thunk)))
      (nitro-emit 'ok id (car r) (cadr r)))))

(define (nitro-handle msg)
  (let ((op (car msg)) (id (cadr msg)))
    (cond
      ((eq? op 'ping)
       (nitro-emit 'pong id))
      ((eq? op 'eval)
       (nitro-guarded id (lambda () (nitro-eval-string (caddr msg)))))
      ((eq? op 'expand)
       (nitro-guarded id
         (lambda ()
           (let* ((form (read (open-input-string (caddr msg))))
                  (expanded (expand form)))
             (list (format "~s" expanded) "")))))
      ((eq? op 'complete)
       (nitro-guarded id
         (lambda ()
           (list (nitro-string-join " "
                   (map symbol->string (nitro-complete (caddr msg))))
                 ""))))
      ((eq? op 'describe)
       (nitro-guarded id
         (lambda () (list (nitro-describe (caddr msg)) ""))))
      ((eq? op 'load)
       (nitro-guarded id
         (lambda () (nitro-eval-string (format "(load ~s)" (caddr msg))))))
      (else
       (nitro-emit 'error id "unknown op")))))

;; The editor writes its datums after this script on the same stdin; each
;; read consumes exactly one protocol message.
(let loop ()
  (let ((msg (read)))
    (unless (eof-object? msg)
      (guard (c (#t (nitro-emit 'error -1 (format "~s" c))))
        (nitro-handle msg))
      (loop))))
