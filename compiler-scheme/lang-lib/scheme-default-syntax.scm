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

  ;; Install/replace one key in the current continuation frame's mark map.
  ;; The helper lambda is called tail-position when the form is tail-position
  ;; (tailcalls transfer mark_map/frame_id, so the same frame is updated), and
  ;; non-tail-position otherwise (a fresh helper frame keeps the mark from
  ;; leaking while outer-frame marks remain visible as a separate frame).
  ;; key/val are evaluated as non-tail arguments before the mark is installed.
  (define-syntax with-continuation-mark
    (syntax-rules ()
      [(_ key val body)
       ((lambda (keyv valv)
          (%set-current-frame-marks!
           (%mark-map-set (%get-current-frame-marks) keyv valv))
          body)
        key val)]))

  ;; dynamic-wind delegates to the trusted control-module wrapper so multiple
  ;; values returned by thunk pass through before/after cleanup without being
  ;; treated as a single-value context error.  Nonlocal exits are handled by
  ;; %wind-step in the control layer.
  (define-syntax dynamic-wind
    (syntax-rules ()
      [(_ before thunk after)
       (%dynamic-wind before thunk after)]))

  (provide define let let* letrec letrec* begin0 case cond when
           unless and or append list
           with-continuation-mark dynamic-wind))
