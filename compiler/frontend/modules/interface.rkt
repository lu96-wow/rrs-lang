#lang racket/base
(require "../../types/api.rkt")

;; Module interface stream (0019).  For the first slice it carries concrete
;; macro exports plus the raw require/provide forms.  Value/type/label
;; signatures are filled later by language consumers.

(provide (struct-out module-interface)
         make-module-interface
         resolve-provide-macros
         provide-form-datums)

(require racket/list
         racket/match
         "../../common/api.rkt")

(struct module-interface
  (path lang macro-exports value-exports type-exports label-exports
        requires provides protocol)
  #:transparent)

(define (make-module-interface path lang macro-exports requires provides protocol
                               #:value-exports [value-exports (hash)]
                               #:type-exports [type-exports (hash)]
                               #:label-exports [label-exports (hash)])
  (module-interface path lang macro-exports
                    value-exports type-exports label-exports
                    requires provides protocol))

(define (provide-form-datums provides)
  (define (specs-of d)
    (cond
      [(and (pair? d) (eq? (car d) 'provide)) (cdr d)]
      [(and (pair? d) (eq? (car d) 'override)) (specs-of (cadr d))]
      [else '()]))
  (append* (for/list ([f (in-list provides)])
             (specs-of (stx->datum f)))))

(define (name-spec-name n)
  (cond
    [(symbol? n) n]
    [(and (pair? n) (memq (car n) '(value type macro))) (cadr n)]
    [else (error 'interface "bad name-spec: ~a" n)]))

(define (name-spec-macro? n explicit?)
  (cond
    [(symbol? n) (not explicit?)]
    [(and (pair? n) (eq? (car n) 'macro)) #t]
    [(and (pair? n) (memq (car n) '(value type))) #f]
    [else (error 'interface "bad name-spec: ~a" n)]))

;; Resolve the macro space of one or more (provide ...) forms.
;;
;; local-macros    : name -> transformer (defined in this module)
;; imported-macros : name -> transformer (imported from requires)
(define (resolve-provide-macros provides local-macros imported-macros)
  (define visible (make-hash))
  (for ([(n t) (in-hash imported-macros)]) (hash-set! visible n t))
  (for ([(n t) (in-hash local-macros)]) (hash-set! visible n t))

  (define (lookup-macro name explicit?)
    (define t (hash-ref visible name #f))
    (cond
      [t t]
      [explicit? (error 'interface "provide (macro ~a): not a macro" name)]
      [else #f]))

  (define (materialize spec)
    (cond
      [(symbol? spec)
       (define t (lookup-macro spec #f))
       (if t (list (cons spec t)) '())]

      [(pair? spec)
       (case (car spec)
         [(macro)
          (match spec
            [(list 'macro id)
             (define n (name-spec-name id))
             (list (cons (name-spec-name id) (lookup-macro n #t)))]
            [_ (error 'interface "bad (macro ...) provide spec: ~a" spec)])]
         [(value type) '()]
         [(all-defined-out)
          (for/list ([(n t) (in-hash local-macros)]) (cons n t))]
         [(all-from-out)
          ;; Origin tracking is not implemented yet; export all imported macros.
          (for/list ([(n t) (in-hash imported-macros)]) (cons n t))]
         [(rename-out)
          (append*
           (for/list ([pr (in-list (cdr spec))])
             (match pr
               [(list old new)
                (define old-name (name-spec-name old))
                (define t (lookup-macro old-name (name-spec-macro? old #t)))
                (if t (list (cons (name-spec-name new) t)) '())]
               [_ (error 'interface "bad rename-out pair: ~a" pr)])))]
         [(prefix-out)
          (match spec
            [(list 'prefix-out prefix sub ...)
             (define p (name-spec-name prefix))
             (for/list ([pr (in-list (append* (map materialize sub)))])
               (cons (string->symbol (format "~a~a" p (cdr pr))) (cdr pr)))]
            [_ (error 'interface "bad prefix-out: ~a" spec)])]
         [(except-out)
          (match spec
            [(list 'except-out sub names ...)
             (define drop (map name-spec-name names))
             (for/list ([pr (in-list (materialize sub))]
                        #:unless (memq (car pr) drop))
               pr)]
            [_ (error 'interface "bad except-out: ~a" spec)])]
         [else (error 'interface "bad provide spec: ~a" spec)])]

      [else (error 'interface "bad provide spec: ~a" spec)]))

  (define out (make-hash))
  (for ([pr (in-list (append* (map materialize (provide-form-datums provides))))])
    (define n (car pr))
    (define t (cdr pr))
    (define old (hash-ref out n #f))
    (when (and old (not (eq? old t)))
      (error 'interface "conflicting macro exports for ~a" n))
    (hash-set! out n t))
  out)
