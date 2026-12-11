#lang racket/base
(require "../../types/api.rkt")

;; Resolve rt `provide` specs into value/type export tables for module-interface.

(provide resolve-rt-provides)

(require racket/list
         racket/match
         "../../common/api.rkt"
         "../../frontend/modules/api.rkt"
         "declare.rkt")

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
    [else (error 'rt-provide "bad name-spec: ~a" n)]))

(define (resolve-rt-provides decls provides
                             #:imported-values [imported-values (hash)]
                             #:imported-types [imported-types (hash)])
  (define funs (rt-declarations-funs decls))
  (define globals (rt-declarations-globals decls))
  (define types (rt-declarations-types decls))

  (define (value-payload name)
    (cond
      [(hash-ref funs name #f) (cons 'procedure (hash-ref funs name))]
      [(hash-ref globals name #f) (cons 'variable (hash-ref globals name))]
      [else #f]))

  (define (type-payload name)
    (type-env-lookup types name))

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
       (if (and (pair? ls) (eq? (car ls) 'path) (pair? (cdr ls)))
           (list 'type (cadr ls) t)
           '()))))

  (define (lookup name)
    (append
     (let ([v (value-payload name)]) (if v (list (list 'value name v)) '()))
     (let ([t (type-payload name)]) (if t (list (list 'type name t)) '()))))

  (define (materialize spec)
    (cond
      [(symbol? spec) (lookup spec)]
      [(pair? spec)
       (case (car spec)
         [(value)
          (match spec
            [(list 'value id)
             (define name (name-spec-name id))
             (define v (value-payload name))
             (if v (list (list 'value name v)) '())]
            [_ (error 'rt-provide "bad value provide: ~a" spec)])]
         [(type)
          (match spec
            [(list 'type id)
             (define name (name-spec-name id))
             (define t (type-payload name))
             (if t (list (list 'type name t)) '())]
            [_ (error 'rt-provide "bad type provide: ~a" spec)])]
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
           (for/list ([pr (in-list (cdr spec))])
             (match pr
               [(list old new)
                (define old-name (name-spec-name old))
                (define new-name (name-spec-name new))
                (for/list ([e (in-list (lookup old-name))])
                  (list (car e) new-name (caddr e)))]
               [_ (error 'rt-provide "bad rename-out pair: ~a" pr)])))]
         [(prefix-out)
          (match spec
            [(list 'prefix-out prefix sub ...)
             (define p (name-spec-name prefix))
             (for/list ([e (in-list (append* (map materialize sub)))])
               (list (car e)
                     (string->symbol (format "~a~a" p (cadr e)))
                     (caddr e)))]
            [_ (error 'rt-provide "bad prefix-out: ~a" spec)])]
         [(except-out)
          (match spec
            [(list 'except-out sub names ...)
             (define drop (map name-spec-name names))
             (for/list ([e (in-list (materialize sub))]
                        #:unless (memq (cadr e) drop))
               e)]
            [_ (error 'rt-provide "bad except-out: ~a" spec)])]
         [else (error 'rt-provide "bad provide spec: ~a" spec)])]
      [else (error 'rt-provide "bad provide spec: ~a" spec)]))

  (define value-out (make-hash))
  (define type-out (make-hash))
  (for ([e (in-list (append* (map materialize (provide-form-datums provides))))])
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
