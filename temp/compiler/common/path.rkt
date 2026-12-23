#lang racket/base

;; Module path values and filesystem-boundary conversion.
;;
;; Internal module identity is an immutable `path-value`: an absolute flag plus
;; a vector of symbol components.  Its printable view is `(module-path (a b))`
;; or `(module-path (/ a b))`; the boundary datum form is the usual list path.

(provide
 module-path?
 module-path
 make-module-path
 module-path-absolute?
 module-path-components
 module-path->datum
 datum->module-path
 module-path-key
 module-path=?
 module-path-list
 file-path->module-path
 module-path->file-path
 module-source-directory)

(require racket/list
         racket/path
         "printable.rkt")

(define (symbol-list? x)
  (and (list? x) (andmap symbol? x)))

(struct path-value (absolute? components)
  #:transparent
  #:property prop:printable
  (lambda (self)
    (list 'module-path (path-value->datum self))))

(define (module-path? x) (path-value? x))

(define (path-value->datum p)
  (define comps
    (for/list ([c (in-vector (path-value-components p))]) c))
  (if (path-value-absolute? p)
      (cons '/ comps)
      comps))

(define (normalize-components components)
  (define xs
    (cond
      [(vector? components) (vector->list components)]
      [(list? components) components]
      [else (raise-argument-error 'module-path "symbol list or vector" components)]))
  (unless (and (pair? xs) (andmap symbol? xs))
    (raise-argument-error 'module-path "non-empty list of symbols" components))
  xs)

(define (make-module-path components [absolute? #f])
  (define xs (normalize-components components))
  (when (and absolute? (equal? (car xs) '/))
    (set! xs (cdr xs)))
  (unless (pair? xs)
    (raise-argument-error 'module-path "non-empty path components" components))
  (path-value (and absolute? #t) (list->vector xs)))

;; Public constructor accepting either a component list/vector or a datum path.
(define (module-path components [absolute? #f])
  (cond
    [(module-path? components)
     (unless (not absolute?)
       (raise-argument-error 'module-path "path or component list" components))
     components]
    [else (make-module-path components absolute?)]))

(define (module-path-absolute? p)
  (unless (module-path? p) (raise-argument-error 'module-path-absolute? "module-path?" p))
  (path-value-absolute? p))

(define (module-path-components p)
  (unless (module-path? p) (raise-argument-error 'module-path-components "module-path?" p))
  (vector->list (path-value-components p)))

(define (module-path->datum p)
  (unless (module-path? p) (raise-argument-error 'module-path->datum "module-path?" p))
  (path-value->datum p))

(define (datum->module-path d)
  (cond
    [(module-path? d) d]
    [(symbol? d) (make-module-path (list d) #f)]
    [(and (symbol-list? d) (pair? d) (eq? (car d) '/))
     (make-module-path (cdr d) #t)]
    [(and (symbol-list? d) (pair? d))
     (make-module-path d #f)]
    [else
     (raise-argument-error 'datum->module-path "module path datum" d)]))

;; Canonical module identity key: the immutable path-value struct itself, not
;; its printable datum list.  Hash/table keys and graph identity use this value.
(define (module-path-key p)
  (datum->module-path p))

(define (module-path=? a b)
  (define pa (datum->module-path a))
  (define pb (datum->module-path b))
  (and (eq? (path-value-absolute? pa) (path-value-absolute? pb))
       (equal? (path-value-components pa) (path-value-components pb))))

(define (module-path-list p)
  (module-path->datum p))

(define (file-path->module-path path)
  (define p (if (path? path) path (string->path path)))
  (define parts
    (for/list ([part (in-list (explode-path p))])
      (string->symbol (path->string part))))
  (if (and (pair? parts) (equal? (car parts) '/))
      (make-module-path (cdr parts) #t)
      (make-module-path parts #f)))

(define (module-path->file-path p)
  (define comps (module-path-components p))
  (define pieces
    (for/list ([seg (in-list comps)])
      (string->path (symbol->string seg))))
  (cond
    [(null? pieces)
     (if (module-path-absolute? p)
         (string->path "/")
         (raise-argument-error 'module-path->file-path "non-empty module path" p))]
    [(module-path-absolute? p)
     (apply build-path (string->path "/") pieces)]
    [else (apply build-path pieces)]))

(define (module-source-directory p)
  (and (module-path? p)
       (module-path-absolute? p)
       (path-only (module-path->file-path p))))
