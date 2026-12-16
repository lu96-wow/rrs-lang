(module #%scheme-default-syntax scheme
  ;; Default scheme surface macros.  This module has no runtime forms; the
  ;; shared macro frontend consumes define-syntax and drops the pure macro
  ;; module from runtime compilation.

  (define-syntax define
    (syntax-rules ()
      [(_ (name arg ...) body ...)
       (#%define-values (name) (lambda (arg ...) body ...))]
      [(_ name expr)
       (#%define-values (name) expr)]))

  (define-syntax let
    (syntax-rules ()
      [(_ ((x e) ...) body ...)
       ((lambda (x ...) body ...) e ...)]))

  (define-syntax let*
    (syntax-rules ()
      [(_ () body ...)
       (let () body ...)]
      [(_ ((x e) more ...) body ...)
       (let ((x e)) (let* (more ...) body ...))]))

  (define-syntax cond
    (syntax-rules (else)
      [(_ (else body ...))
       (begin body ...)]
      [(_ (test body ...))
       (if test (begin body ...) #f)]
      [(_ (test body ...) rest ...)
       (if test (begin body ...) (cond rest ...))]))

  (define-syntax when
    (syntax-rules ()
      [(_ test body ...)
       (if test (begin body ...) #f)]))

  (define-syntax unless
    (syntax-rules ()
      [(_ test body ...)
       (if test #f (begin body ...))]))

  (define-syntax and
    (syntax-rules ()
      [(_) #t]
      [(_ e) e]
      [(_ e rest ...) (if e (and rest ...) #f)]))

  (define-syntax or
    (syntax-rules ()
      [(_) #f]
      [(_ e) e]
      [(_ e rest ...) (let ((t e)) (if t t (or rest ...)))]))

  (define-syntax with-continuation-mark
    (syntax-rules ()
      [(_ key val body ...)
       (%with-continuation-mark key val (lambda () body ...))]))

  (provide define let let* cond when unless and or with-continuation-mark))
