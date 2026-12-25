#lang racket/base

;; scheme minimal core parser over macro-expanded module syntax.
;;
;; Output is binding-resolved: lexical variables carry unique integer binding
;; ids, globals carry unique id symbols, and lambdas are lifted to top-level
;; sc-function entries with explicit free-variable lists.

(provide parse-scheme-module parse-scheme-program)

(require racket/list
         racket/vector
         "../../abi/scheme.rkt"
         "../../../compiler/common/api.rkt"
         "../../../compiler/common/topo.rkt"
         "../../../compiler/macro/model.rkt"
         (prefix-in mp: "module-project.rkt")
         "ast.rkt")

(define parse-error raise-syntax-error)

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2)
    (= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)
    (cons . 2) (car . 1) (cdr . 1)
    (pair? . 1) (null? . 1) (eq? . 2) (not . 1)
    (%capture-continuation . 0) (%resume-continuation . 2)
    (%capture-delimited-continuation . 1)
    (%resume-delimited-continuation . 2)
    (%resume-composable-continuation . 2)
    (%apply-delimited-continuation . 4)
    (%apply-composable-continuation . 4)
    (%abort-to-prompt . 2)
    (%call-with-prompt . 2)
    (%get-current-prompt . 0) (%set-current-prompt! . 1)
    (%get-current-winders . 0) (%set-current-winders! . 1)
    (%get-current-frame-marks . 0) (%set-current-frame-marks! . 1)
    (%get-current-frame-id . 0)
    (%current-mark-set-first . 2)
    (%continuation-winders . 1)
    (%continuation-prompt-chain . 1)
    (%continuation-boundary-tag . 1)
    (%no-matching-prompt . 0)
    (%make-prompt . 5)
    (%prompt-tag . 1) (%prompt-handler . 1) (%prompt-parent . 1)
    (%prompt-outer-k . 1) (%prompt-entry-winders . 1)
    (%make-mark . 3)
    (%mark-key . 1) (%mark-val . 1) (%mark-next . 1)
    (%make-winder . 3) (%make-winder-clone . 4)
    (%winder-before . 1) (%winder-after . 1)
    (%winder-parent . 1) (%winder-origin . 1) (%winder-depth . 1)
    (%make-vector . 2) (%make-string . 2) (%make-bytevector . 2)
    (%make-hash-object . 2)
    (boolean? . 1) (fixnum? . 1) (char? . 1)
    (char->integer . 1) (integer->char . 1)
    (char=? . 2) (char<? . 2) (char<=? . 2) (char>? . 2) (char>=? . 2)
    (string? . 1) (string-length . 1) (string-ref . 2) (string-set! . 3)
    (vector? . 1) (vector-length . 1) (vector-ref . 2) (vector-set! . 3)
    (bytevector? . 1) (bytevector-length . 1)
    (bytevector-u8-ref . 2) (bytevector-u8-set! . 3)
    (symbol? . 1) (%symbol-id . 1) (%symbol-from-id . 1)
    (hash? . 1) (%hash-buckets . 1) (%hash-count . 1) (%hash-mode . 1)
    (%hash-count-set! . 2)
    (procedure? . 1)
    (%type-error . 0) (%unspecified . 0)
    (%make-values-0 . 0)
    (%make-values-2 . 2) (%make-values-3 . 3) (%make-values-4 . 4)
    (%make-values-5 . 5) (%make-values-6 . 6) (%make-values-7 . 7)
    (%make-values-8 . 8)
    (%values? . 1) (%values-count . 1) (%values-ref . 2)
    (%mark-set? . 1) (%mark-set-count . 1) (%mark-set-ref . 2)
    (%single-value . 1)
    (%current-marks-bundle . 1)
    (%arity-error . 0)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

(define (datum->constant who stx)
  (define d (stx-e stx))
  (cond
    [(exact-integer? d)
     (unless (and (>= d abi-fixnum-least) (<= d abi-fixnum-greatest))
       (parse-error who (format "integer out of fixnum range: ~a" d) stx))
     (sc-const (scheme-make-fixnum d))]
    [(boolean? d) (sc-const (if d abi-immediate-true abi-immediate-false))]
    [(null? d) (sc-const abi-immediate-null)]
    [else
     (parse-error who (format "unsupported scheme literal: ~s" (stx->datum stx)) stx)]))

(define (tagged-datum->constant who datum form)
  (cond
    [(exact-integer? datum)
     (unless (and (>= datum abi-fixnum-least) (<= datum abi-fixnum-greatest))
       (parse-error who (format "integer out of fixnum range: ~a" datum) form))
     (sc-const (scheme-make-fixnum datum))]
    [(boolean? datum) (sc-const (if datum abi-immediate-true abi-immediate-false))]
    [(null? datum) (sc-const abi-immediate-null)]
    [else
     (parse-error who (format "unsupported quoted constant: ~s" datum) form)]))

(define (char-name->codepoint who name form)
  (define s (symbol->string name))
  (cond
    [(string=? s "space") #x20]
    [(string=? s "newline") #x0a]
    [(string=? s "tab") #x09]
    [(string=? s "return") #x0d]
    [(string=? s "nul") #x00]
    [(string=? s "null") #x00]
    [(string=? s "alarm") #x07]
    [(string=? s "backspace") #x08]
    [(string=? s "escape") #x1b]
    [(string=? s "delete") #x7f]
    [(= (string-length s) 1) (char->integer (string-ref s 0))]
    [(and (>= (string-length s) 2) (char=? (string-ref s 0) #\x))
     (define v (string->number (substring s 2)))
     (if (and (exact-integer? v) (<= 0 v #x10FFFF)
              (not (<= #xD800 v #xDFFF)))
         v
         (parse-error who (format "invalid character literal: ~a" s) form))]
    [else (parse-error who (format "unsupported character name: ~a" s) form)]))

(define (bytes-form-bytes who els form)
  (unless (and (pair? els) (eq? (stx-e (car els)) '#%bytes))
    (parse-error who "expected #%bytes form" form))
  (list->bytes
   (for/list ([x (in-list (cdr els))])
     (define d (stx-e x))
     (unless (and (exact-integer? d) (<= 0 d 255))
       (parse-error who "bytevector literal element must be a byte" form))
     d)))

(define (parse-string-form who els form)
  (define bs (bytes-form-bytes* who els form))
  (with-handlers ([exn:fail?
                   (lambda (_)
                     (parse-error who "invalid UTF-8 string literal" form))])
    (sc-string-lit (bytes->string/utf-8 bs))))

(define (bytes-form-bytes* who els form)
  (unless (and (pair? els) (eq? (stx-e (car els)) '#%string))
    (parse-error who "expected #%string form" form))
  (list->bytes
   (for/list ([x (in-list (cdr els))])
     (define d (stx-e x))
     (unless (and (exact-integer? d) (<= 0 d 255))
       (parse-error who "string literal element must be a byte" form))
     d)))

(define (parse-char-form who els form)
  (unless (and (= (length els) 2) (identifier? (cadr els)))
    (parse-error who "malformed character literal" form))
  (sc-const (scheme-make-char
             (char-name->codepoint who (stx-e (cadr els)) form))))

(define (parse-quoted-list who stx globals state)
  (cond
    [(syntax-null? stx) (sc-const abi-immediate-null)]
    [(identifier? stx)
     (define gid (parse-state-symbol-intern-gid state))
     (unless gid
       (parse-error who "symbol literal requires trusted string->symbol" stx))
     (sc-app (sc-global-ref gid)
             (vector (sc-string-lit (symbol->string (stx-e stx)))))]
    [(syntax-pair? stx)
     (define head-stx (syntax-car stx))
     (define head (and (identifier? head-stx) (stx-e head-stx)))
     (case head
       [(#%string)
        (define els (stx-elems who stx))
        (parse-string-form who els stx)]
       [(#%bytes)
        (define els (stx-elems who stx))
        (sc-bytes-lit (bytes-form-bytes who els stx))]
       [(#%utf8)
        (define els (stx-elems who stx))
        (parse-char-form who els stx)]
       [(#%vector)
        (define els (stx-elems who stx))
        (sc-vector-lit
         (list->vector (for/list ([x (in-list (cdr els))])
                         (parse-quoted-list who x globals state))))]
       [else
        (sc-prim 'cons
                 (vector (parse-quoted-list who head-stx globals state)
                         (parse-quoted-list who (syntax-cdr stx) globals state)))])]
    [else
     (define d (stx-e stx))
     (cond
       [(exact-integer? d) (datum->constant who stx)]
       [(boolean? d) (datum->constant who stx)]
       [(null? d) (datum->constant who stx)]
       [(char? d) (sc-const (scheme-make-char (char->integer d)))]
       [(string? d) (sc-string-lit d)]
       [else
        (parse-error who (format "unsupported quoted constant: ~s" (stx->datum stx)) stx)])]))

(define (parse-expr-form-literal who head els globals state form)
  (case head
    [(#%string)
     (parse-string-form who els form)]
    [(#%bytes)
     (sc-bytes-lit (bytes-form-bytes who els form))]
    [(#%utf8)
     (parse-char-form who els form)]
    [(#%vector)
     (sc-vector-lit
      (list->vector (for/list ([x (in-list (cdr els))])
                      (parse-quoted-list who x globals state))))]
    [else
     (parse-error who (format "unsupported literal form: ~a" head) form)]))

;; context for one lifted function
(struct fctx (parent visible param-set free-rev) #:mutable)
(struct parse-state (functions-rev fn-counter binding-counter check-single?
                     symbol-intern-gid) #:mutable)

(define (record-binding-use! ctx bid)
  (when ctx
    (unless (or (hash-has-key? (fctx-param-set ctx) bid)
                (memv bid (fctx-free-rev ctx)))
      (set-fctx-free-rev! ctx (cons bid (fctx-free-rev ctx)))
      (record-binding-use! (fctx-parent ctx) bid))))

(define (fresh-binding! state)
  (define id (parse-state-binding-counter state))
  (set-parse-state-binding-counter! state (add1 id))
  id)

(define (fresh-fn-id! state)
  (define n (parse-state-fn-counter state))
  (set-parse-state-fn-counter! state (add1 n))
  (string->symbol (format "sc_fn_~a" n)))

(define (trivially-single? e)
  ;; Constants, lexical/global variable references, and closure literals can
  ;; never be a multi-value bundle: user code cannot bind/create one without a
  ;; checked expression.  Skipping checks here keeps normal calls/devirt shapes.
  (or (sc-const? e) (sc-var? e) (sc-global-ref? e) (sc-closure? e)))

(define (wrap-single state e)
  (if (and (parse-state-check-single? state)
           (not (trivially-single? e)))
      (sc-prim '%single-value (vector e))
      e))

(define (parse-expr who stx ctx globals state)
  (define (expr x) (parse-expr who x ctx globals state))
  (define (single x) (wrap-single state (expr x)))
  (cond
    [(fixnum-or-bool-or-null? stx)
     (datum->constant who stx)]
    [(identifier? stx)
     (define name (stx-e stx))
     (define bid (and ctx (hash-ref (fctx-visible ctx) name #f)))
     (cond
       [bid
        (record-binding-use! ctx bid)
        (sc-var bid)]
       [else
        (define gid (hash-ref globals name #f))
        (if gid
            (sc-global-ref gid)
            (parse-error who (format "unbound scheme variable: ~a" name) stx))])]
    [(syntax-pair? stx)
     (define els (stx-elems who stx))
     (define head-stx (car els))
     (define head (and (identifier? head-stx) (stx-e head-stx)))
     (case head
       [(quote)
        (unless (= (length els) 2)
          (parse-error who "quote expects one datum" stx))
        (parse-quoted-list who (cadr els) globals state)]
       [(#%string #%bytes #%utf8 #%vector)
        (parse-expr-form-literal who head els globals state stx)]
       [(#%datum)
        (unless (= (length els) 2)
          (parse-error who "#%datum expects one datum" stx))
        (datum->constant who (cadr els))]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (sc-if (single (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(begin)
        (parse-begin who (cdr els) ctx globals state stx)]
       [(lambda)
        (parse-lambda who stx ctx globals state)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place-id (cadr els))
        (unless (identifier? place-id)
          (parse-error who "set! only supports variable place" place-id))
        (define name (stx-e place-id))
        (define bid (and ctx (hash-ref (fctx-visible ctx) name #f)))
        (cond
          [bid
           (record-binding-use! ctx bid)
           (sc-set! bid (single (caddr els)))]
          [else
           (define gid (hash-ref globals name #f))
           (if gid
               (sc-global-set! gid (single (caddr els)))
               (parse-error who (format "set! of unbound variable: ~a" name) stx))])]
       [(#%app)
        (unless (>= (length els) 2)
          (parse-error who "malformed #%app" stx))
        (parse-application who (cadr els) (cddr els) ctx globals state stx)]
       [(quote-syntax)
        (parse-error who "quote-syntax is expansion-time only" stx)]
       [else
        (define arity (primitive-arity head))
        ;; Primitive only when the head symbol is not shadowed lexically or globally.
        (define shadowed?
          (and head
               (or (and ctx (hash-ref (fctx-visible ctx) head #f))
                   (hash-ref globals head #f))))
        (if (and arity (not shadowed?))
            (let ([args (cdr els)])
              (unless (= (length args) arity)
                (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
              (sc-prim head (list->vector (for/list ([a (in-list args)]) (single a)))))
            (parse-application who head-stx (cdr els) ctx globals state stx))])]
    [else
     (parse-error who (format "unsupported scheme expression: ~s" (stx->datum stx)) stx)]))

(define (fixnum-or-bool-or-null? stx)
  (define d (stx-e stx))
  (or (exact-integer? d) (boolean? d) (null? d)))

(define (parse-begin who forms ctx globals state form)
  (cond
    [(null? forms) (sc-const abi-immediate-unspecified)]
    [(null? (cdr forms)) (parse-expr who (car forms) ctx globals state)]
    [else
     (sc-begin
      (list->vector (for/list ([e (in-list forms)])
                      (parse-expr who e ctx globals state))))]))

(define (parse-application who callee-stx arg-stxs ctx globals state form)
  ;; primitive check for a plain head identifier
  (define head (and (identifier? callee-stx) (stx-e callee-stx)))
  (define arity (and head (primitive-arity head)))
  (define shadowed?
    (and head
         (or (and ctx (hash-ref (fctx-visible ctx) head #f))
             (hash-ref globals head #f))))
  (if (and arity (not shadowed?))
      (begin
        (unless (= (length arg-stxs) arity)
          (parse-error who (format "primitive ~a expects ~a args" head arity) form))
        (sc-prim head
                 (list->vector
                  (for/list ([a (in-list arg-stxs)])
                    (wrap-single state (parse-expr who a ctx globals state))))))
      (sc-app (wrap-single state (parse-expr who callee-stx ctx globals state))
              (list->vector
               (for/list ([a (in-list arg-stxs)])
                 (wrap-single state (parse-expr who a ctx globals state)))))))

(define (parse-formals who formals-stx)
  ;; Returns (values required-stx-list rest-stx-or-#f).
  (let loop ([x formals-stx] [acc '()])
    (cond
      [(null? (stx-e x)) (values (reverse acc) #f)]
      [(syntax-pair? x)
       (define id (syntax-car x))
       (unless (identifier? id)
         (parse-error who "lambda formals must be identifiers" formals-stx))
       (loop (syntax-cdr x) (cons id acc))]
      [(identifier? x) (values (reverse acc) x)]
      [else
       (parse-error who "lambda formals must be an identifier list" formals-stx)])))

(define (parse-lambda who stx ctx globals state)
  (define els (stx-elems who stx))
  (unless (>= (length els) 3)
    (parse-error who "lambda requires formals and body" stx))
  (define formals-stx (cadr els))
  (define-values (formal-ids rest-stx) (parse-formals who formals-stx))
  (define visible
    (hash-copy (if ctx (fctx-visible ctx) (make-hash))))
  (define param-set (make-hash))
  (define param-ids
    (for/vector ([f (in-list formal-ids)])
      (define bid (fresh-binding! state))
      (hash-set! visible (stx-e f) bid)
      (hash-set! param-set bid #t)
      bid))
  (define rest-id
    (and rest-stx
         (let ([bid (fresh-binding! state)])
           (hash-set! visible (stx-e rest-stx) bid)
           (hash-set! param-set bid #t)
           bid)))
  (define child (fctx ctx visible param-set '()))
  (define body (parse-begin who (cddr els) child globals state stx))
  (define fn-id (fresh-fn-id! state))
  (define free-ids (list->vector (reverse (fctx-free-rev child))))
  (define fn (sc-function fn-id fn-id param-ids rest-id free-ids body))
  (set-parse-state-functions-rev!
   state (cons fn (parse-state-functions-rev state)))
  (sc-closure fn-id free-ids))

;; ---------------------------------------------------------------------------
;; module parsing (provider-first multi-module merge)

(struct raw-scm (path requires provides items) #:transparent)
;; Module items are variant structs; no tagged-list `(define ...)`/`(expr ...)`
;; records pass between scheme parse stages.
(struct raw-scm-define (name expr-stx) #:transparent)
(struct raw-scm-expr (expr-stx) #:transparent)

(define (module-form-head? f sym)
  (eq? (syntax-head-symbol f) sym))

(define (flatten-top-forms forms)
  (append*
   (for/list ([f (in-list forms)])
     (if (module-form-head? f 'begin)
         (flatten-top-forms (cdr (stx-elems 'scheme-parse f)))
         (list f)))))

(define (normalize-module-path d)
  (cond
    [(module-path? d) d]
    [(or (symbol? d) (list? d)) (datum->module-path d)]
    [else (raise-argument-error 'normalize-module-path "module path" d)]))

(define (parse-raw-module module)
  (define who 'scheme-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'scheme)
    (parse-error who (format "expected scheme module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define path (normalize-module-path (macro-module-path module)))
  (define forms (flatten-top-forms (vector->list (macro-module-syntax module))))
  (define requires-rev '())
  (define provides-rev '())
  (define items-rev '())
  (define defined (make-hash))
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (cond
      [(eq? h 'require)
       (set! requires-rev (append (mp:parse-scheme-require-form f) requires-rev))]
      [(eq? h 'provide)
       (set! provides-rev (append (mp:parse-scheme-provide-form f) provides-rev))]
      [(eq? h '#%define-values)
       (define els (stx-elems who f))
       (unless (= (length els) 3)
         (parse-error who "only single-value #%define-values is supported" f))
       (define id-stx (cadr els))
       (define id-elems
         (cond
           [(identifier? id-stx) (list id-stx)]
           [else (syntax-list-elements id-stx)]))
       (unless (and id-elems (= (length id-elems) 1) (identifier? (car id-elems)))
         (parse-error who "only single-value #%define-values (name) is supported" f))
       (define name (stx-e (car id-elems)))
       (when (hash-has-key? defined name)
         (parse-error who (format "duplicate scheme definition: ~a" name) f))
       (hash-set! defined name #t)
       (set! items-rev (cons (raw-scm-define name (caddr els)) items-rev))]
      [else
       (set! items-rev (cons (raw-scm-expr f) items-rev))]))
  (raw-scm path
           (remove-duplicates (reverse requires-rev))
           (remove-duplicates (reverse provides-rev))
           (reverse items-rev)))

(define (module-init-name path)
  (define parts
    (for/list ([p (in-list (module-path->datum path))])
      (if (symbol? p) (symbol->string p) (format "~a" p))))
  (string->symbol (string-append "sc_module_init_"
                                 (apply string-append
                                        (for/list ([p (in-list parts)])
                                          (string-append p "_"))))))

(define (parse-raw-program raw-mods entry-key)
  (define who 'scheme-parse)
  (define by-path (make-hash))
  (for ([m (in-list raw-mods)])
    (define p (raw-scm-path m))
    (when (hash-has-key? by-path p)
      (parse-error who (format "duplicate scheme module: ~a" p) #f))
    (hash-set! by-path p m))
  ;; Resolve require edges to scheme modules; built-in protocol/base modules
  ;; are handled by the parser and do not participate in the runtime module graph.
  (define deps-by-path (make-hash))
  (for ([m (in-list raw-mods)])
    (define p (raw-scm-path m))
    (define deps
      (remove-duplicates
       (append*
        (for/list ([r (in-list (raw-scm-requires m))])
          (for/list ([dep (in-list (mp:require-spec-dependency-paths r))])
            (cond
              [(hash-has-key? by-path dep)
               (unless (equal? dep p) dep)]
              [else
               (parse-error who
                            (format "module ~a requires unknown scheme module ~a"
                                    p dep)
                            #f)]))))))
    (hash-set! deps-by-path p deps))
  (define ordered-paths
    (topological-order
     (map raw-scm-path raw-mods)
     (append*
      (for/list ([m (in-list raw-mods)])
        (define p (raw-scm-path m))
        (for/list ([d (in-list (hash-ref deps-by-path p))])
          (cons p d))))
     #:error-name 'scheme-parse
     #:error-kind 'module
     #:cycle-label "scheme module require"))
  ;; Assign globally unique global ids to each module's own definitions.
  (define defs-by-path (make-hash)) ; path -> hash name->gid
  (define globals-by-path (make-hash)) ; path -> vector sc-global
  (define module-counter 0)
  (for ([m (in-list raw-mods)])
    (define p (raw-scm-path m))
    (define name->gid (make-hash))
    (define def-index 0)
    (define gdefs
      (for/list ([item (in-list (raw-scm-items m))])
        (if (raw-scm-define? item)
            (let* ([name (raw-scm-define-name item)]
                   [gid (string->symbol
                         (format "sc_g_~a_~a" module-counter def-index))])
              (set! def-index (add1 def-index))
              (hash-set! name->gid name gid)
              (sc-global gid name))
            #f)))
    (hash-set! defs-by-path p name->gid)
    (hash-set! globals-by-path p
               (list->vector (filter (lambda (x) x) gdefs)))
    (set! module-counter (add1 module-counter)))
  ;; Build per-module visible value environments and export maps in
  ;; provider-first order, applying require/provide projection specs.
  (define env-by-path (make-hash)) ; path -> hash local-name -> (cons gid source-path)
  (define exports-by-path (make-hash)) ; path -> hash public-name -> gid
  (for ([p (in-list ordered-paths)])
    (define m (hash-ref by-path p))
    (define local-defs (hash-ref defs-by-path p))
    (define env (make-hash))
    (for ([(name gid) (in-hash local-defs)])
      (hash-set! env name (cons gid p)))
    (define imports
      (mp:project-require-specs (raw-scm-requires m) exports-by-path))
    (for ([(name entry) (in-hash imports)])
      (define old (hash-ref env name #f))
      (when (and old (not (equal? (car old) (car entry))))
        (parse-error who (format "binding ~a conflicts in module ~a" name p) #f))
      (hash-set! env name entry))
    (define exports
      (mp:materialize-provide-specs (raw-scm-provides m) p local-defs env
                                    exports-by-path))
    (hash-set! env-by-path p env)
    (hash-set! exports-by-path p exports))
  ;; Parse module items in provider-first order with shared state.  The
  ;; trusted (scheme control) runtime facade manages values bundles internally;
  ;; all user modules get single-value context checks inserted.
  (define control-path (datum->module-path '(scheme control)))
  (define state
    (parse-state '() 0 0 #t
                 (let ([cdefs (hash-ref defs-by-path control-path (lambda () (hash)))])
                   (hash-ref cdefs 'string->symbol #f))))
  (define parsed-modules
    (for/hash ([p (in-list ordered-paths)])
      (set-parse-state-check-single?! state (not (module-path=? p control-path)))
      (define m (hash-ref by-path p))
      (define env (hash-ref env-by-path p))
      (define gmap
        (for/hash ([(name entry) (in-hash env)])
          (values name (car entry))))
      (define defs-map (hash-ref defs-by-path p))
      (define items
        (for/vector ([item (in-list (raw-scm-items m))])
          (cond
            [(raw-scm-define? item)
             (define name (raw-scm-define-name item))
             (define gid (hash-ref defs-map name))
             (sc-define gid
                        (wrap-single
                         state
                         (parse-expr who (raw-scm-define-expr-stx item)
                                     #f gmap state)))]
            [else
             (parse-expr who (raw-scm-expr-expr-stx item)
                         #f gmap state)])))
      (values p (sc-module p (module-init-name p)
                           (hash-ref globals-by-path p)
                           items))))
  (define modules (for/vector ([p (in-list ordered-paths)]) (hash-ref parsed-modules p)))
  (define globals
    (list->vector
     (append* (for/list ([p (in-list ordered-paths)])
                (vector->list (hash-ref globals-by-path p))))))
  (define entry-gid
    (hash-ref (hash-ref defs-by-path entry-key) 'main #f))
  (unless entry-gid
    (parse-error who "entry scheme module must define main" #f))
  ;; The default (scheme control) module supplies %run-under-root-prompt; when
  ;; present the synthesized entry wrapper installs a root default prompt and
  ;; barrier around program initialization and main.  Programs compiled with
  ;; custom default paths that omit it fall back to the bare entry call.
  (define entry-wrapper
    (let ([control-raw
           (for/first ([m (in-list raw-mods)]
                       #:when (module-path=? (raw-scm-path m) control-path))
             m)])
      (and control-raw
           (let ([defs (hash-ref defs-by-path control-path (lambda () #f))])
             (and defs (hash-ref defs '%run-under-root-prompt #f))))))
  (sc-program entry-gid
              entry-wrapper
              (list->vector (reverse (parse-state-functions-rev state)))
              globals
              modules))

(define (parse-scheme-module module)
  (define raw (parse-raw-module module))
  (parse-raw-program (list raw) (raw-scm-path raw)))

(define (parse-scheme-program modules entry-path)
  (define who 'scheme-parse)
  (define scheme-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'scheme)) modules))
  (define user-modules
    (filter (lambda (m)
              (not (mp:builtin-scheme-module-path? (macro-module-path m))))
            scheme-mods))
  (unless (pair? user-modules)
    (error who "no scheme module to compile"))
  (define raw-mods (map parse-raw-module user-modules))
  (define entry-key
    (cond
      [entry-path
       (define ep (normalize-module-path entry-path))
       (unless (for/or ([m (in-list raw-mods)])
                 (module-path=? (raw-scm-path m) ep))
         (error who "entry scheme module not found: ~a"
                (module-path->datum ep)))
       ep]
      [else (raw-scm-path (car (reverse raw-mods)))]))
  (parse-raw-program raw-mods entry-key))
