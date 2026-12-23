(module #%scheme-default-syntax scheme
  ;; Default scheme surface macros.  This module has no runtime forms; the
  ;; shared macro frontend consumes define-syntax and drops the pure macro
  ;; module from runtime compilation.

  (define-syntax define
    (syntax-rules ()
      [(_ (name arg ...) body ...)
       (#%define-values (name) (lambda (arg ...) body ...))]
      [(_ (name . formals) body ...)
       (#%define-values (name) (lambda formals body ...))]
      [(_ name expr)
       (#%define-values (name) expr)]))

  (define-syntax let
    (syntax-rules ()
      [(_ name ((x e) ...) body ...)
       ((letrec ((name (lambda (x ...) body ...))) name) e ...)]
      [(_ ((x e) ...) body ...)
       ((lambda (x ...) body ...) e ...)]))

  (define-syntax let*
    (syntax-rules ()
      [(_ () body ...)
       (let () body ...)]
      [(_ ((x e) more ...) body ...)
       (let ((x e)) (let* (more ...) body ...))]))

  (define-syntax letrec
    (syntax-rules ()
      [(_ () body ...)
       (let () body ...)]
      [(_ ((x e) ...) body ...)
       (let ((x #f) ...)
         (set! x e) ...
         body ...)]))

  (define-syntax letrec*
    (syntax-rules ()
      [(_ bindings body ...)
       (letrec bindings body ...)]))

  (define-syntax begin0
    (syntax-rules ()
      [(_ e rest ...)
       (let ((tmp e)) rest ... tmp)]))

  (define-syntax case-lambda
    (syntax-rules ()
      [(_ (formals body ...) ...)
       (#%case-lambda (lambda formals body ...) ...)]))

  (define-syntax case-clauses
    (syntax-rules (else)
      [(_ key) #f]
      [(_ key (else body ...)) (begin body ...)]
      [(_ key ((datum ...) body ...) rest ...)
       (if (member key '(datum ...))
           (begin body ...)
           (case-clauses key rest ...))]))

  (define-syntax case
    (syntax-rules (else)
      [(_ key clause ...)
       (let ((case-key key))
         (case-clauses case-key clause ...))]))

  (define-syntax cond
    (syntax-rules (else =>)
      [(_) #f]
      [(_ (else body ...))
       (begin body ...)]
      [(_ (test => proc))
       (let ((v test)) (if v (proc v) #f))]
      [(_ (test => proc) rest ...)
       (let ((v test)) (if v (proc v) (cond rest ...)))]
      [(_ (test))
       (let ((v test)) (if v v #f))]
      [(_ (test) rest ...)
       (let ((v test)) (if v v (cond rest ...)))]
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

  (define-syntax append
    (syntax-rules ()
      [(_) '()]
      [(_ x) x]
      [(_ x y) (%append2 x y)]
      [(_ x y rest ...) (%append2 x (append y rest ...))]))

  (define-syntax list
    (syntax-rules ()
      [(_) '()]
      [(_ x rest ...) (cons x (list rest ...))]))

  (define-syntax vector
    (syntax-rules ()
      [(_ x ...) (list->vector (list x ...))]))

  (define-syntax define-struct
    (syntax-rules ()
      [(_ name (field ...))
       (#%define-struct name (field ...))]))

  (define-syntax struct
    (syntax-rules ()
      [(_ name (field ...))
       (#%define-struct name (field ...))]))

  (provide define let let* letrec letrec* begin0 case-lambda case cond when
           unless and or with-continuation-mark append list vector
           define-struct struct))
