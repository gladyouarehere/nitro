;; nitro-bb.clj — stateful Clojure/Babashka evaluator for nitro.
;;
;; The editor launches `bb -e <this-program>` and sends one EDN-compatible
;; request datum per line on stdin. Replies use the same line-framed shapes as
;; the Chez client: (pong id), (ok id "value" "output"), and
;; (error id "message"). The current namespace and definitions survive every
;; request, which makes eval, completion, describe, and macroexpand useful as a
;; live development loop.

(require '[clojure.string :as string])

(defn nitro-reply [value]
  (println (pr-str value))
  (flush))

(defn nitro-read-all [text]
  (let [reader (java.io.PushbackReader. (java.io.StringReader. text))]
    (loop [forms []]
      (let [form (read {:eof ::nitro-eof} reader)]
        (if (= form ::nitro-eof)
          forms
          (recur (conj forms form)))))))

(defn nitro-eval-text [text]
  (let [values (atom [])
        output (with-out-str
                 (doseq [form (nitro-read-all text)]
                   (swap! values conj (eval form))))]
    [(if (seq @values)
       (string/join "\n" (map pr-str @values))
       "<void>")
     output]))

(defn nitro-error-message [error]
  (or (ex-message error) (pr-str error)))

(defn nitro-type [value]
  (cond
    (var? value) "var"
    (fn? value) "function"
    (nil? value) "nil"
    (keyword? value) "keyword"
    (symbol? value) "symbol"
    (map? value) "map"
    (vector? value) "vector"
    (set? value) "set"
    (sequential? value) "sequence"
    (string? value) "string"
    (number? value) "number"
    (boolean? value) "boolean"
    :else (.getName (class value))))

(defn nitro-describe [name]
  (if-let [resolved (resolve (symbol name))]
    (let [value (if (var? resolved) @resolved resolved)
          m (meta resolved)]
      (string/join "\n"
                   (remove nil?
                           [(str "bound to: " (pr-str value))
                            (str "type: " (nitro-type value))
                            (when (:arglists m) (str "args: " (:arglists m)))])))
    (str name " is unbound")))

(defn nitro-complete [prefix]
  (->> (ns-publics *ns*)
       keys
       (map str)
       (filter #(.startsWith ^String % prefix))
       sort
       (string/join " ")))

(defn nitro-handle [message]
  (let [op (first message)
        id (second message)
        arg (nth message 2 nil)]
    (try
      (case op
        ping (nitro-reply (list 'pong id))
        eval (let [[value output] (nitro-eval-text arg)]
               (nitro-reply (list 'ok id value output)))
        expand (nitro-reply
                (list 'ok id
                      (pr-str (macroexpand (first (nitro-read-all arg))))
                      ""))
        complete (nitro-reply (list 'ok id (nitro-complete arg) ""))
        describe (nitro-reply (list 'ok id (nitro-describe arg) ""))
        load (let [[value output] (nitro-eval-text (slurp arg))]
               (nitro-reply (list 'ok id value output)))
        (nitro-reply (list 'error id "unknown op")))
      (catch Throwable error
        (nitro-reply (list 'error id (nitro-error-message error)))))))

(loop []
  (let [message (read {:eof ::nitro-eof} *in*)]
    (when-not (= message ::nitro-eof)
      (nitro-handle message)
      (recur))))
