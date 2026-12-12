#lang racket/base
(require "../../types/api.rkt")

;; Resolve rt `provide` specs into value/type export tables for module-interface.
;;
;; Export names are deliberately textual.  Local lookup, however, resolves the
;; provided identifier through its scopes to an hname first, so a macro-
;; introduced definition with the same spelling is not accidentally exported.

(provide resolve-rt-provides)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/api.rkt"
         "../../frontend/modules/api.rkt"
         "declare.rkt")

(define (spec-symbol s)
  (cond [(identifier? s) (stx-e s)]
        [(symbol? s) s]
        [else #f]))

(define (name-spec-name n)
  (or (spec-symbol n)
      (cond
        [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
        [else (error 'rt-provide "bad name-spec: ~a" n)])))

(define (spec-elements s)
  (and (stx? s) (syntax-list-elements s)))

(define (specs-of-provide form)
  (define els (spec-elements form))
  (cond
    [(and els (eq? (stx-e (car els)) 'provide)) (cdr els)]
    [(and els (eq? (stx-e (car els)) 'override))
     (define inner (cadr els))
     (specs-of-provide inner)]
    [else '()]))

(define (provide-specs provides)
  (append* (for/list ([f (in-list provides)]) (specs-of-provide f))))

(define (resolve-rt-provides decls provides
                             #:imported-values [imported-values (hash)]
                             #:imported-types [imported-types (hash)])
  (define funs (rt-declarations-funs decls))
  (define globals (rt-declarations-globals decls))
  (define types (rt-declarations-types decls))
  (define fun-by-hname (rt-declarations-fun-by-hname decls))
  (define global-by-hname (rt-declarations-global-by-hname decls))
  (define type-by-hname (rt-declarations-type-by-hname decls))

  (define (resolve-value-id id)
    (cond
      [(identifier? id)
       (define b (resolve id 0 'value (lambda (_p _s _n) #f)))
       (cond
         [(eq? b 'ambiguous)
          (error 'rt-provide "ambiguous provided value: ~a" (stx-e id))]
         [(binding? b)
          (define hn (binding-hname b))
          (cond
            [(hash-ref fun-by-hname hn #f) => (lambda (info) (cons 'procedure info))]
            [(hash-ref global-by-hname hn #f) => (lambda (b) (cons 'variable b))]
            [else #f])]
         [else #f])]
      [else
       (cond
         [(hash-ref funs id #f) => (lambda (info) (cons 'procedure info))]
         [(hash-ref globals id #f) => (lambda (b) (cons 'variable b))]
         [else #f])]))

  (define (resolve-type-id id)
    (cond
      [(identifier? id)
       (define b (resolve id 0 'type (lambda (_p _s _n) #f)))
       (cond
         [(eq? b 'ambiguous)
          (error 'rt-provide "ambiguous provided type: ~a" (stx-e id))]
         [(binding? b) (hash-ref type-by-hname (binding-hname b) #f)]
         [else #f])]
      [else (type-env-lookup types id)]))

  (define (lookup-space id space)
    (define name (or (spec-symbol id) (name-spec-name id)))
    (case space
      [(value)
       (define v (resolve-value-id id))
       (if v (list (list 'value name v)) '())]
      [(type)
       (define t (resolve-type-id id))
       (if t (list (list 'type name t)) '())]
      [else '()]))

  (define (all-defined)
    (append
     (for/list ([d (in-list (rt-declarations-decls decls))])
       (cond
         [(rt-var-decl? d)
          (list 'value (rt-var-decl-name d)
                (cons 'variable (rt-var-decl-binding d)))]
         [(rt-fun-decl? d)
          (list 'value (rt-fun-decl-name d)
                (cons 'procedure (rt-fun-decl-info d)))]
         [else (error 'rt-provide "bad declaration")]))
     (for/list ([t (in-list (rt-declarations-structs decls))])
       (define ls (label-chain-labels (type-labels t)))
       (if (pair? ls)
           (list 'type (last ls) t)
           '()))))

  (define (lookup id)
    (append (lookup-space id 'value) (lookup-space id 'type)))

  (define (materialize spec)
    (cond
      [(or (identifier? spec) (symbol? spec)) (lookup spec)]
      [(pair? (stx-e spec))
       (define els (spec-elements spec))
       (define head (and els (stx-e (car els))))
       (case head
         [(value)
          (match els
            [(list _ id) (lookup-space id 'value)]
            [_ (error 'rt-provide "bad value provide: ~a" (stx->datum spec))])]
         [(type)
          (match els
            [(list _ id) (lookup-space id 'type)]
            [_ (error 'rt-provide "bad type provide: ~a" (stx->datum spec))])]
         [(macro) '()]
         [(all-defined-out) (all-defined)]
         [(all-from-out)
          (append
           (for/list ([(n e) (in-hash imported-values)])
             (list 'value n e))
           (for/list ([(n t) (in-hash imported-types)])
             (list 'type n t)))]
         [(rename-out)
          (append*
           (for/list ([pr (in-list (cdr els))])
             (define pe (spec-elements pr))
             (match pe
               [(list old new)
                (define old-name (spec-symbol old))
                (define new-name (or (spec-symbol new) (name-spec-name new)))
                (for/list ([e (in-list (lookup old))])
                  (list (car e) new-name (caddr e)))]
               [_ (error 'rt-provide "bad rename-out pair: ~a" (stx->datum pr))])))]
         [(prefix-out)
          (match els
            [(list _ prefix sub ...)
             (define p (or (spec-symbol prefix) (name-spec-name prefix)))
             (for/list ([e (in-list (append* (map materialize sub)))])
               (list (car e)
                     (string->symbol (format "~a~a" p (cadr e)))
                     (caddr e)))]
            [_ (error 'rt-provide "bad prefix-out: ~a" (stx->datum spec))])]
         [(except-out)
          (match els
            [(list _ sub names ...)
             (define drop (map (lambda (n) (or (spec-symbol n) (name-spec-name n))) names))
             (for/list ([e (in-list (materialize sub))]
                        #:unless (memq (cadr e) drop))
               e)]
            [_ (error 'rt-provide "bad except-out: ~a" (stx->datum spec))])]
         [else (error 'rt-provide "bad provide spec: ~a" (stx->datum spec))])]
      [else (error 'rt-provide "bad provide spec: ~a" (stx->datum spec))]))

  (define value-out (make-hash))
  (define type-out (make-hash))
  (for ([e (in-list (append* (map materialize (provide-specs provides))))])
    (define space (car e))
    (define name (cadr e))
    (define payload (caddr e))
    (case space
      [(value)
       (define old (hash-ref value-out name #f))
       (when (and old (not (equal? old payload)))
         (error 'rt-provide "conflicting value export ~a" name))
       (hash-set! value-out name payload)]
      [(type)
       (define old (hash-ref type-out name #f))
       (when (and old (not (equal? old payload)))
         (error 'rt-provide "conflicting type export ~a" name))
       (hash-set! type-out name payload)]))
  (values value-out type-out))
