#lang racket/base

;; rt parser: declared program + syntax bodies -> raw AST.
;;
;; Module interfaces, binding identities, exports/imports and signatures are
;; resolved by declare.rkt.  This pass only lowers expressions to raw AST and
;; assigns dense function-local ids to parameters/let bindings; type inference
;; lives in check.rkt.

(provide parse-rt-module/raw parse-rt-program/raw
         primitive-arity primitive-arities)

(require racket/list
         racket/string
         racket/vector
         "../../common/api.rkt"
         "raw-ast.rkt"
         "declare.rkt"
         "types.rkt"
         "diagnostic.rkt")

;; ---------------------------------------------------------------------------
;; local binding identity + parse context

(struct local-entry (id type) #:transparent)

;; `next-local` is a box shared by the whole function expression so every
;; parameter/let binding gets a dense function-local id.  References carry that
;; id; source names are kept only for diagnostics.
(struct parse-ctx (locals sigs resolve next-local) #:transparent)

(define (fresh-local-id! ctx)
  (define b (parse-ctx-next-local ctx))
  (define id (unbox b))
  (set-box! b (add1 id))
  id)

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2) (/ . 2) (rem . 2) (neg . 1)
    (= . 2) (!= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)
    (land . 2) (lor . 2) (lnot . 1)
    (band . 2) (bor . 2) (bxor . 2) (bnot . 1)
    (shl . 2) (shr . 2) (sar . 2)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

;; ---------------------------------------------------------------------------
;; literal normalization helpers

(define char-name-table
  (hasheq 'space 32
          'newline 10
          'tab 9
          'return 13
          'nul 0
          'null 0
          'altmode 27
          'backspace 8
          'delete 127
          'escape 27
          'alarm 7
          'vtab 11
          'page 12))

(define (parse-char-code who spec-stx form)
  (define name (stx-e spec-stx))
  (unless (symbol? name)
    (parse-error who (format "bad character spec: ~s" name) form))
  (define str (symbol->string name))
  (define code
    (cond
      [(hash-ref char-name-table name #f) => values]
      [(and (> (string-length str) 1)
            (char=? (string-ref str 0) #\x))
       (define hex (substring str 1))
       (unless (regexp-match? #px"^[0-9a-fA-F]+$" hex)
         (parse-error who (format "bad hex character spec: ~a" str) form))
       (string->number hex 16)]
      [(= (string-length str) 1)
       (char->integer (string-ref str 0))]
      [else
       (parse-error who (format "unknown character name: ~a" name) form)]))
  (unless (and (exact-integer? code)
               (<= 0 code #x10FFFF)
               (not (<= #xD800 code #xDFFF)))
    (parse-error who (format "character code out of Unicode scalar range: ~a" code)
                 form))
  code)

(define (parse-byte-elements who elems form validate-utf8?)
  (define vals
    (for/list ([e (in-list elems)])
      (define v (stx-e e))
      (unless (and (exact-integer? v) (<= 0 v 255))
        (parse-error who "byte element must be an exact integer in 0..255" e))
      v))
  (define bs (list->bytes vals))
  (when validate-utf8?
    (with-handlers ([exn:fail?
                     (lambda (_e)
                       (parse-error who "string literal is not valid UTF-8" form))])
      (bytes->string/utf-8 bs)))
  bs)

;; ---------------------------------------------------------------------------
;; expressions

(define (parse-expr who stx ctx)
  (define (expr x) (parse-expr who x ctx))
  (define locals (parse-ctx-locals ctx))
  (define sigs (parse-ctx-sigs ctx))
  (define resolve (parse-ctx-resolve ctx))
  (define (expect-global name form)
    (define b (hash-ref resolve name #f))
    (unless b
      (parse-error who (format "unbound rt global: ~a" name) form))
    b)
  (cond
    [(exact-integer? (stx-e stx)) (raw-int (stx-e stx))]
    [(boolean? (stx-e stx)) (raw-bool (stx-e stx))]
    [(identifier? stx)
     (define name (stx-e stx))
     (define local-entry (hash-ref locals name #f))
     (cond
       [local-entry
        (raw-var (local-entry-id local-entry) name (local-entry-type local-entry))]
       [else
        (define b (hash-ref resolve name #f))
        (cond
          [(and b (binding-decl-global? (rt-binding-decl b)))
           (raw-global-ref (rt-binding-id b)
                           (binding-decl-global-type (rt-binding-decl b)))]
          [else
           (parse-error who (format "unbound rt variable: ~a" name) stx)])])]
    [(and (syntax-pair? stx) (identifier? (syntax-car stx)))
     (define els (stx-elems who stx))
     (define head (stx-e (car els)))
     (case head
       [(return)
        (define args (cdr els))
        (cond
          [(null? args) (raw-return #f)]
          [(= (length args) 1) (raw-return (expr (car args)))]
          [else (parse-error who "malformed return" stx)])]
       [(begin)
        (define args (cdr els))
        (cond
          [(null? args) (raw-void)]
          [(null? (cdr args)) (expr (car args))]
          [else
           (raw-begin
            (list->vector (for/list ([e (in-list args)]) (expr e))))])]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (raw-if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
       [(when)
        (unless (>= (length els) 2)
          (parse-error who "when requires test" stx))
        (raw-when (expr (cadr els))
                  (list->vector (for/list ([e (in-list (cddr els))]) (expr e))))]
       [(while)
        (unless (>= (length els) 2)
          (parse-error who "while requires test" stx))
        (raw-while (expr (cadr els))
                   (list->vector (for/list ([e (in-list (cddr els))]) (expr e))))]
       [(#%utf8)
        (unless (= (length els) 2)
          (parse-error who "#%utf8 literal expects one spec" stx))
        (raw-char (parse-char-code who (cadr els) stx))]
       [(#%string)
        (raw-string (parse-byte-elements who (cdr els) stx #t))]
       [(#%bytes)
        (raw-bytes (parse-byte-elements who (cdr els) stx #f))]
       [(#%vector)
        (raw-vector
         (list->vector (for/list ([e (in-list (cdr els))]) (expr e))))]
       [(let) (parse-let who stx ctx)]
       [(set!)
        (unless (= (length els) 3)
          (parse-error who "set! requires place and value" stx))
        (define place-id (cadr els))
        (unless (identifier? place-id)
          (parse-error who "set! only supports variable place" place-id))
        (define place (stx-e place-id))
        (define local-entry (hash-ref locals place #f))
        (cond
          [local-entry
           (raw-set! (local-entry-id local-entry) place (expr (caddr els))
                     (local-entry-type local-entry))]
          [else
           (define b (hash-ref resolve place #f))
           (cond
             [(and b (binding-decl-global? (rt-binding-decl b)))
              (raw-global-set! (rt-binding-id b) (expr (caddr els))
                              (binding-decl-global-type (rt-binding-decl b)))]
             [else
              (parse-error who (format "set! of unbound variable: ~a" place)
                           place-id)])])]
       [else
        (cond
          [(primitive-arity head)
           => (lambda (arity)
                (define args (cdr els))
                (unless (= (length args) arity)
                  (parse-error who (format "primitive ~a expects ~a args" head arity) stx))
                (raw-prim head
                         (list->vector
                          (for/list ([e (in-list args)]) (expr e)))))]
          [(hash-has-key? sigs head)
           (define sig (hash-ref sigs head))
           (define b (expect-global head stx))
           (define args (cdr els))
           (define param-types (rt-signature-param-types sig))
           (unless (= (length args) (vector-length param-types))
             (parse-error who
                          (format "function ~a expects ~a args"
                                  head (vector-length param-types)) stx))
           (raw-call (rt-binding-id b)
                    (list->vector (for/list ([e (in-list args)]) (expr e)))
                    (rt-signature-ret sig))]
          [else
           (parse-error who (format "unbound rt function: ~a" head) stx)])])]
    [else
     (parse-error who (format "unsupported rt expression: ~s" (stx->datum stx)) stx)]))

(define (parse-let who stx ctx)
  (define els (stx-elems who stx))
  (unless (>= (length els) 2)
    (parse-error who "malformed let" stx))
  (define bindings-stx (cadr els))
  (define body-stx (cddr els))
  (define bindings (stx-elems who bindings-stx))
  (define env (make-hash (hash->list (parse-ctx-locals ctx))))
  (define next-local (parse-ctx-next-local ctx))
  (define (ctx-with env*)
    (parse-ctx env* (parse-ctx-sigs ctx) (parse-ctx-resolve ctx) next-local))
  (define parsed-rev '())
  (for ([b (in-list bindings)])
    (define b-els (stx-elems who b))
    (unless (= (length b-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define lhs-els (stx-elems who (car b-els)))
    (unless (= (length lhs-els) 2)
      (parse-error who "let binding must be ((type name) init)" b))
    (define ty (parse-type who (car lhs-els) b))
    (define name-id (cadr lhs-els))
    (unless (identifier? name-id)
      (parse-error who "let binding name must be a symbol" b))
    (define name-s (stx-e name-id))
    (define init (parse-expr who (cadr b-els) (ctx-with env)))
    (define id (fresh-local-id! ctx))
    (hash-set! env name-s (local-entry id ty))
    (set! parsed-rev (cons (raw-let-binding id name-s ty init) parsed-rev)))
  (define body-exprs
    (for/list ([e (in-list body-stx)])
      (parse-expr who e (ctx-with env))))
  (unless (pair? body-exprs)
    (parse-error who "let body must be non-empty" stx))
  (raw-let (list->vector (reverse parsed-rev))
          (list->vector body-exprs)))

;; ---------------------------------------------------------------------------
;; declared program -> raw AST

(define (parse-declared-program dp)
  (define who 'rt-parse)
  (define modules (declared-program-modules dp))
  (define module-results
    (for/list ([m (in-vector modules)])
      (define path (declared-module-path m))
      (define init-name (declared-module-init-name m))
      (define visible (declared-module-visible m))
      (define sigs (declared-module-sigs m))
      (define empty-locals (make-hash))
      ;; Globals are parsed independently: each init expression has its own
      ;; local-id namespace.
      (define parsed-globals
        (for/vector ([g (in-vector (declared-module-globals m))])
          (define ctx (parse-ctx empty-locals sigs visible (box 0)))
          (define init
            (parse-expr who (decl-global-init-stx g) ctx))
          (raw-global (decl-global-id g) (decl-global-type g) init)))
      (define parsed-functions
        (for/vector ([f (in-vector (declared-module-functions m))])
          (define params (decl-function-params f))
          (define locals (make-hash))
          (for ([p (in-vector params)])
            (hash-set! locals (raw-param-name p)
                       (local-entry (raw-param-id p) (raw-param-type p))))
          (define ctx (parse-ctx locals sigs visible
                                 (box (vector-length params))))
          (define body
            (for/vector ([e (in-list (decl-function-body-stx f))])
              (parse-expr who e ctx)))
          (raw-function (decl-function-id f) params
                        (decl-function-ret f) body)))
      (list (raw-module path init-name parsed-globals)
            parsed-functions
            parsed-globals)))
  (define raw-modules
    (for/vector ([r (in-list module-results)]) (car r)))
  (define functions
    (list->vector
     (append* (for/list ([r (in-list module-results)])
                (vector->list (cadr r))))))
  (define globals
    (list->vector
     (append* (for/list ([r (in-list module-results)])
                (vector->list (caddr r))))))
  (raw-program (declared-program-entry dp) functions globals raw-modules))

(define (parse-rt-module/raw module)
  (define-values (declared ddiags) (declare-rt-module module))
  (if (not declared)
      (values #f ddiags)
      (let-values ([(raw pdiags) (run-rt-pass
                                  (lambda () (parse-declared-program declared)))])
        (values raw (append ddiags pdiags)))))

(define (parse-rt-program/raw modules entry-path)
  (define-values (declared ddiags) (declare-rt-program modules entry-path))
  (if (not declared)
      (values #f ddiags)
      (let-values ([(raw pdiags) (run-rt-pass
                                  (lambda () (parse-declared-program declared)))])
        (values raw (append ddiags pdiags)))))
