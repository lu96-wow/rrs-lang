#lang racket/base

;; scheme minimal core parser over macro-expanded module syntax.
;;
;; Output is binding-resolved: lexical variables carry unique integer binding
;; ids, globals carry unique id symbols, and lambdas are lifted to top-level
;; sc-function entries with explicit free-variable lists.

(provide parse-scheme-module parse-scheme-program)

(require racket/list
         racket/vector
         "../../abi/api.rkt"
         "../../common/api.rkt"
         "../../macro/model.rkt"
         "ast.rkt")

(define parse-error raise-syntax-error)

(define (stx-elems who x)
  (define e (syntax-list-elements x))
  (unless e (parse-error who "expected proper syntax list" x))
  e)

(define primitive-arities
  '((+ . 2) (- . 2) (* . 2)
    (= . 2) (< . 2) (<= . 2) (> . 2) (>= . 2)))

(define (primitive-arity name)
  (define hit (assq name primitive-arities))
  (and hit (cdr hit)))

(define (fixnum-tag n)
  (bitwise-ior (arithmetic-shift n abi-tag-bits) abi-tag-fixnum))

(define (datum->constant who stx)
  (define d (stx-e stx))
  (cond
    [(exact-integer? d)
     (unless (and (>= d abi-fixnum-least) (<= d abi-fixnum-greatest))
       (parse-error who (format "integer out of fixnum range: ~a" d) stx))
     (sc-const (fixnum-tag d))]
    [(boolean? d) (sc-const (if d abi-immediate-true abi-immediate-false))]
    [(null? d) (sc-const abi-immediate-null)]
    [else
     (parse-error who (format "unsupported scheme literal: ~s" (stx->datum stx)) stx)]))

(define (tagged-datum->constant who datum form)
  (cond
    [(exact-integer? datum)
     (unless (and (>= datum abi-fixnum-least) (<= datum abi-fixnum-greatest))
       (parse-error who (format "integer out of fixnum range: ~a" datum) form))
     (sc-const (fixnum-tag datum))]
    [(boolean? datum) (sc-const (if datum abi-immediate-true abi-immediate-false))]
    [(null? datum) (sc-const abi-immediate-null)]
    [else
     (parse-error who (format "unsupported quoted constant: ~s" datum) form)]))

;; context for one lifted function
(struct fctx (parent visible param-set free-rev) #:mutable)
(struct parse-state (functions-rev fn-counter binding-counter) #:mutable)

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

(define (parse-expr who stx ctx globals state)
  (define (expr x) (parse-expr who x ctx globals state))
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
        (tagged-datum->constant who (stx->datum (cadr els)) stx)]
       [(#%datum)
        (unless (= (length els) 2)
          (parse-error who "#%datum expects one datum" stx))
        (datum->constant who (cadr els))]
       [(if)
        (unless (= (length els) 4)
          (parse-error who "if requires test, then, else" stx))
        (sc-if (expr (cadr els)) (expr (caddr els)) (expr (cadddr els)))]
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
           (unless (hash-has-key? (fctx-param-set ctx) bid)
             (parse-error who
                          (format "set! of captured/non-parameter binding ~a is not supported yet" name)
                          stx))
           (sc-set! bid (expr (caddr els)))]
          [else
           (define gid (hash-ref globals name #f))
           (if gid
               (sc-global-set! gid (expr (caddr els)))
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
              (sc-prim head (list->vector (for/list ([a (in-list args)]) (expr a)))))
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
                    (parse-expr who a ctx globals state)))))
      (sc-app (parse-expr who callee-stx ctx globals state)
              (list->vector
               (for/list ([a (in-list arg-stxs)])
                 (parse-expr who a ctx globals state))))))

(define (parse-lambda who stx ctx globals state)
  (define els (stx-elems who stx))
  (unless (>= (length els) 3)
    (parse-error who "lambda requires formals and body" stx))
  (define formals-stx (cadr els))
  (define formal-ids (stx-elems who formals-stx))
  (for ([f (in-list formal-ids)])
    (unless (identifier? f)
      (parse-error who "lambda formals must be identifiers" formals-stx)))
  (define visible
    (hash-copy (if ctx (fctx-visible ctx) (make-hash))))
  (define param-set (make-hash))
  (define param-ids
    (for/vector ([f (in-list formal-ids)])
      (define bid (fresh-binding! state))
      (hash-set! visible (stx-e f) bid)
      (hash-set! param-set bid #t)
      bid))
  (define child (fctx ctx visible param-set '()))
  (define body (parse-begin who (cddr els) child globals state stx))
  (define fn-id (fresh-fn-id! state))
  (define free-ids (list->vector (reverse (fctx-free-rev child))))
  (define fn (sc-function fn-id fn-id param-ids free-ids body))
  (set-parse-state-functions-rev!
   state (cons fn (parse-state-functions-rev state)))
  (sc-closure fn-id free-ids))

;; ---------------------------------------------------------------------------
;; module parsing

(define (module-form-head? f sym)
  (eq? (syntax-head-symbol f) sym))

(define (flatten-top-forms forms)
  (append*
   (for/list ([f (in-list forms)])
     (if (module-form-head? f 'begin)
         (flatten-top-forms (cdr (stx-elems 'scheme-parse f)))
         (list f)))))

(define (parse-module-forms module entry-path)
  (define who 'scheme-parse)
  (unless (macro-module? module)
    (error who "expected macro-module, got ~s" module))
  (unless (eq? (macro-module-lang module) 'scheme)
    (parse-error who (format "expected scheme module, got ~a" (macro-module-lang module))
                 (macro-module-source-form module)))
  (define path (module-path->datum (macro-module-path module)))
  (define forms (flatten-top-forms (vector->list (macro-module-syntax module))))
  (define raw-defs-rev '())
  (define raw-items-rev '())
  (define seen-names (make-hash))
  (for ([f (in-list forms)])
    (define h (syntax-head-symbol f))
    (cond
      [(memq h '(require provide))
       ;; default syntax require is already consumed; single-module baseline
       (void)]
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
       (when (hash-has-key? seen-names name)
         (parse-error who (format "duplicate scheme definition: ~a" name) f))
       (hash-set! seen-names name #t)
       (set! raw-defs-rev (cons (list name (caddr els)) raw-defs-rev))
       (set! raw-items-rev (cons (list 'define name (caddr els)) raw-items-rev))]
      [else
       (set! raw-items-rev (cons (list 'expr f) raw-items-rev))]))
  (define raw-defs (reverse raw-defs-rev))
  (define globals-map (make-hash))
  (define global-defs
    (for/list ([d (in-list raw-defs)] [i (in-naturals)])
      (define gid (string->symbol (format "sc_g_~a" i)))
      (hash-set! globals-map (car d) gid)
      (sc-global gid (car d))))
  (define state (parse-state '() 0 0))
  (define items
    (for/vector ([item (in-list (reverse raw-items-rev))])
      (cond
        [(eq? (car item) 'define)
         (define name (cadr item))
         (define gid (hash-ref globals-map name))
         (sc-define gid (parse-expr who (caddr item) #f globals-map state))]
        [else
         (parse-expr who (cadr item) #f globals-map state)])))
  (define main-gid (hash-ref globals-map 'main #f))
  (unless main-gid
    (parse-error who "entry scheme module must define main" #f))
  (define init-name (string->symbol (format "sc_module_init_~a"
                                            (if (list? path)
                                                (apply string-append
                                                       (map (lambda (p) (format "~a_" p)) path))
                                                (format "~a" path)))))
  (define module-unit
    (sc-module path init-name (list->vector global-defs) items))
  (define functions (list->vector (reverse (parse-state-functions-rev state))))
  (sc-program main-gid functions (list->vector global-defs) (vector module-unit)))

(define (parse-scheme-module module)
  (parse-module-forms module #f))

(define (parse-scheme-program modules entry-path)
  (define who 'scheme-parse)
  (define scheme-mods
    (filter (lambda (m) (eq? (macro-module-lang m) 'scheme)) modules))
  (define default-path (datum->module-path '#%scheme-default-syntax))
  (define user-modules
    (filter (lambda (m)
              (not (module-path=? (macro-module-path m) default-path)))
            scheme-mods))
  (unless (pair? user-modules)
    (error who "no scheme module to compile"))
  (define entry-mod
    (cond
      [entry-path
       (define ep (module-path->datum
                   (if (module-path? entry-path)
                       entry-path
                       (datum->module-path entry-path))))
       (or (for/first ([m (in-list user-modules)]
                       #:when (equal? (module-path->datum (macro-module-path m)) ep))
             m)
           (error who "entry scheme module not found: ~a" ep))]
      [else (car (reverse user-modules))]))
  (parse-module-forms entry-mod entry-path))
