#lang racket/base

;; rt parse context, type lookup, and local/module name resolution.

(provide
 (struct-out pctx)
 build-pctx
 src-of
 parse-type-in
 install-local-binding!
 resolve-value
 resolve-function
 lookup-boundary-decl)

(require racket/string
         "../../../common/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../declare/types.rkt"
         "../errors.rkt")

;; ---------------------------------------------------------------------------
;; parse context

(struct pctx
  (world decls path module-scope
   type-env fun-by-key global-by-key fun-decl-by-key boundary-by-key
   [bstate-key #:mutable])
  #:transparent)

(define (build-pctx decls path module-scope [world (make-scope-world)])
  (define type-env (make-hash))
  (for ([td (in-list (rt-declarations-types decls))])
    (when (type-decl? td)
      (hash-set! type-env (type-decl-key td) (type-decl-type td))))
  (define fun-by-key (make-hash))
  (define fun-decl-by-key (make-hash))
  (for ([fd (in-list (rt-declarations-funs decls))])
    (hash-set! fun-by-key (fun-decl-key fd) (list (fun-decl-key fd) (fun-decl-label fd)))
    (hash-set! fun-decl-by-key (fun-decl-key fd) fd))
  (define global-by-key (make-hash))
  (for ([gd (in-list (rt-declarations-globals decls))])
    (hash-set! global-by-key (global-decl-key gd) gd))
  (define boundary-by-key (make-hash))
  (for ([bd (in-list (rt-declarations-boundaries decls))])
    (hash-set! boundary-by-key (boundary-decl-key bd) bd))
  (pctx world decls path module-scope
        type-env fun-by-key global-by-key fun-decl-by-key boundary-by-key
        #f))

(define (lookup-boundary-decl c key)
  (hash-ref (pctx-boundary-by-key c) key #f))

(define (src-of s [fallback #f]) (syntax-src s fallback))

;; ---------------------------------------------------------------------------
;; type lookup and primitive type parsing (same function as declare)

(define (lookup-type-key-in c id)
  (define b (resolve (pctx-world c) id phase-runtime 'type
                       (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous) (rt-fail 'rt-parse "ambiguous type name"
                                 (stx->datum id) (src-of id))]
    [(binding? b)
     (define p (binding-payload b))
     (cond
       [(rt-binding? p) (rt-binding-key p)]
       [else (hname->datum (binding-hname b))])]
    [else #f]))

(define (parse-type-in c form)
  (define (fun-signature-of key)
    (define fd (hash-ref (pctx-fun-decl-by-key c) key #f))
    (and fd (list (fun-decl-param-types fd) (fun-decl-ret fd))))
  (parse-type-syntax form
                     (lambda (id) (lookup-type-key-in c id))
                     (pctx-type-env c)
                     (pctx-fun-by-key c)
                     (pctx-world c)
                     fun-signature-of))

;; ---------------------------------------------------------------------------
;; local bindings

(define (install-local-binding! c id type src)
  ;; id already carries its local scope.
  (when (and (identifier? id)
             (string-prefix? (symbol->string (stx-e id)) "#%"))
    (rt-fail 'rt-parse
             (format "reserved #% identifier cannot be bound: ~a" (stx-e id))
             (stx->datum id) src))
  (define key (make-key (pctx-world c) (stx-e id)))
  (define key-datum (local-key-datum key))
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (rt-fail 'rt-parse
                              (format "duplicate local name: ~a" (stx-e id))
                              (stx->datum id) src))])
    (add-binding! (pctx-world c) (stx-scopes id) 'value (stx-e id)
                  (make-binding 'variable
                                (make-rt-binding 'value key-datum type)
                                (hname 'value key-datum (stx-e id)))
                  phase-runtime #f))
  key-datum)

(define (resolve-value id c)
  (define b (resolve (pctx-world c) id phase-runtime 'value
                     (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (rt-fail 'rt-parse "ambiguous variable" (stx->datum id) (src-of id))]
    [(not (binding? b))
     (rt-fail 'rt-parse (format "unbound variable: ~a" (stx->datum id))
              (stx->datum id) (src-of id))]
    [else
     (define p (binding-payload b))
     (cond
       [(and (rt-binding? p)
             (or (rt-value-binding? p) (rt-const-binding? p)))
        (values (rt-binding-key p) (rt-binding-type p))]
       [(and (rt-binding? p) (rt-procedure-binding? p))
        (rt-fail 'rt-parse
                 (format "function name is not a value: ~a" (stx->datum id))
                 (stx->datum id) (src-of id))]
       [else
        (rt-fail 'rt-parse
                 (format "unbound variable: ~a" (stx->datum id))
                 (stx->datum id) (src-of id))])]))

(define (resolve-function id c)
  (define b (resolve (pctx-world c) id phase-runtime 'value
                     (lambda (_p _s _n) #f)))
  (cond
    [(eq? b 'ambiguous)
     (rt-fail 'rt-parse "ambiguous function" (stx->datum id) (src-of id))]
    [(not (binding? b))
     (rt-fail 'rt-parse (format "unbound function: ~a" (stx->datum id))
              (stx->datum id) (src-of id))]
    [else
     (define p (binding-payload b))
     (unless (and (rt-binding? p) (rt-procedure-binding? p))
       (rt-fail 'rt-parse
                (format "not a function: ~a" (stx->datum id))
                (stx->datum id) (src-of id)))
     (define key (rt-binding-key p))
     (define fd (hash-ref (pctx-fun-decl-by-key c) key #f))
     (unless fd
       (rt-fail 'rt-parse
                (format "missing function declaration: ~a" (stx->datum id))
                (stx->datum id) (src-of id)))
     (values key (fun-decl-label fd) fd)]))
