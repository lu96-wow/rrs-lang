#lang racket/base

;; Syntax-phase primitives available to macro code.

(provide make-phase-primitives)

(require racket/list
         racket/runtime-path
         "../common/api.rkt"
         "context.rkt"
         "initial-env.rkt"
         "../common/error.rkt"
         "phase-env.rkt"
         "syntax-rules.rkt")

(define-runtime-path expand-path "expand.rkt")

(define (require-context)
  (or (current-expansion-context)
      (error 'syntax-local "no active expansion context")))

(define (context-world)
  (ectx-world (require-context)))

(define (make-phase-primitives)
  (define p (make-hash))
  (define (add! name proc) (hash-set! p name proc))

  ;; Phase data uses `nil` as the empty list.  `stx->datum` is a host view,
  ;; so macros can see `nil` for an empty list; keep the list primitives
  ;; Lisp-compatible for that one atom.
  (define (nil-empty? x) (or (null? x) (eq? x 'nil)))
  (define (nil-list? x) (or (list? x) (eq? x 'nil)))
  (define (nil-car x) (if (eq? x 'nil) 'nil (car x)))
  (define (nil-cdr x) (if (eq? x 'nil) 'nil (cdr x)))

  ;; scope / binding
  (add! 'new-scope (lambda (kind) (new-scope (context-world) kind)))
  (add! 'new-interned-scope
        (lambda (kind) (new-interned-scope (context-world) kind)))
  (add! 'add-scope (lambda (s sc) (add-syntax-scope s sc)))
  (add! 'flip-scope (lambda (s sc) (flip-syntax-scope s sc)))
  (add! 'resolve
        (lambda (s [phase #f] [space 'value])
          (define ctx (require-context))
          (resolve (ectx-world ctx) s (or phase (ectx-phase ctx)) space
                   (initial-lookup (ectx-env ctx)))))
  (add! 'add-binding!
        (lambda (scopes space sym b [phase phase-runtime] [replace? #f])
          (add-binding! (context-world) scopes space sym b phase replace?)))

  ;; syntax
  ;; These operate on our printable datum syntax records (common/syntax.rkt),
  ;; not on host Racket syntax objects.  Constructors and spine operations are
  ;; included so phase-language macros can build and inspect syntax directly.
  (add! 'syntax? stx?)
  (add! 'identifier? identifier?)
  (add! 'syntax-e stx-e)
  (add! 'syntax->datum stx->datum)
  (add! 'syntax->list stx->list)
  (add! 'syntax-pair? syntax-pair?)
  (add! 'syntax-null? syntax-null?)
  (add! 'syntax-list? syntax-list?)
  (add! 'syntax-nil? syntax-nil?)
  (add! 'syntax-end? syntax-end?)
  (add! 'syntax-car syntax-car)
  (add! 'syntax-cdr syntax-cdr)
  (add! 'syntax-elements syntax-list-elements)
  (add! 'syntax-scopes stx-scopes)
  (add! 'syntax-srcloc stx-srcloc)
  (add! 'syntax-props stx-props)
  (add! 'make-syntax (lambda (e scopes loc [props '()]) (stx e scopes loc props)))
  (add! 'make-syntax-list make-syntax-list)
  (add! 'make-syntax-nil make-syntax-nil)
  (add! 'make-form-syntax make-form-syntax)
  (add! 'make-introduced-id make-introduced-id)
  (add! 'make-introduced-form make-introduced-form)
  (add! 'empty-scope-set empty-scope-set)
  (add! 'syntax-property stx-property)
  (add! 'syntax-property-set stx-property-set)
  (add! 'syntax-track-origin stx-track-origin)
  (add! 'datum->syntax datum->syntax)
  (add! 'free-identifier=?
        (lambda (a b [phase #f] [space 'all])
          (define ctx (require-context))
          (free-identifier=? (ectx-world ctx) a b
                             (or phase (ectx-phase ctx)) space
                             (initial-lookup (ectx-env ctx)))))
  (add! 'bound-identifier=?
        (lambda (a b [phase #f])
          (bound-identifier=? a b (or phase phase-runtime))))
  (add! 'syntax-local-introduce
        (lambda (s)
          (for/fold ([s s]) ([sc (in-list (current-introduction-scopes))])
            (flip-syntax-scope s sc))))
  (add! 'syntax-local-context
        (lambda ()
          (define ctx (require-context))
          (case (ectx-context ctx)
            [(module) 'module]
            [(top) 'top-level]
            [else 'expression])))
  (add! 'syntax-local-phase-level
        (lambda () (ectx-phase (require-context))))
  (add! 'syntax-local-value
        (lambda (id [phase #f])
          (define ctx (require-context))
          (define ph (or phase (ectx-phase ctx)))
          (define b (resolve (ectx-world ctx) id ph 'macro
                             (initial-lookup (ectx-env ctx))))
          (cond
            [(eq? b 'ambiguous)
             (raise-syntax-error 'syntax-local-value "ambiguous identifier" id)]
            [(not b)
             (raise-syntax-error 'syntax-local-value "unbound identifier" id)]
            [(eq? (binding-kind b) 'transformer)
             (define payload (binding-payload b))
             (if (and (pair? payload) (procedure? (cdr payload)))
                 (cdr payload)
                 payload)]
            [else
             (raise-syntax-error 'syntax-local-value "not a transformer" id)])))
  (add! 'generate-temporaries
        (lambda (ids)
          (define lst (stx->list ids))
          (unless lst
            (raise-argument-error 'generate-temporaries "list of syntax" ids))
          (define fresh (new-scope (context-world) 'macro))
          (for/list ([id (in-list lst)])
            (add-syntax-scope (datum->syntax #f (stx-e id)) fresh))))
  (add! 'local-expand
        (lambda (id [ctx* #f])
          (define expand (dynamic-require expand-path 'local-expand))
          (define base (require-context))
          (define ctx
            (cond
              [(not ctx*) base]
              [(ectx? ctx*) ctx*]
              [else
               (define context
                 (case ctx*
                   [(expression) 'expression]
                   [(module) 'module]
                   [(top-level top) 'top]
                   [else (error 'local-expand "bad context: ~a" ctx*)]))
               (make-ectx (ectx-world base)
                          (ectx-env base)
                          #:phase (ectx-phase base)
                          #:context context
                          #:phase-env (ectx-phase-env base)
                          #:intro (ectx-intro base)
                          #:only-immediate? (ectx-only-immediate? base))]))
          (expand id ctx)))
  (add! 'raise-syntax-error
        (lambda (who msg form) (raise-syntax-error who msg form)))

  ;; Boot helpers for syntax-rules / syntax-case.
  (add! 'syntax-case-match match-syntax)
  (add! 'syntax-case-ref
        (lambda (bindings sym)
          (define p (assq sym bindings))
          (if p
              (cdr p)
              (error 'syntax-case-ref "unbound pattern variable: ~a" sym))))
  (add! 'syntax-case-template expand-template)

  ;; ordinary values
  (for ([pr (in-list
             (list
              (cons 'pair? pair?) (cons 'null? nil-empty?)
              (cons 'boolean? boolean?) (cons 'number? number?)
              (cons 'fixnum? fixnum?) (cons 'char? char?)
              (cons 'string? string?) (cons 'symbol? symbol?)
              (cons 'vector? vector?) (cons 'bytevector? bytes?)
              (cons 'procedure? procedure?) (cons 'box? box?)
              (cons 'eq? eq?) (cons 'eqv? eqv?) (cons 'equal? equal?) (cons 'memv memv)
              (cons 'cons cons) (cons 'list list) (cons 'vector vector)
              (cons 'car nil-car) (cons 'cdr nil-cdr)
              (cons 'list? nil-list?) (cons 'length length)
              (cons 'list-ref list-ref) (cons 'list-tail list-tail)
              (cons 'append append) (cons 'reverse reverse)
              (cons '+ +) (cons '- -) (cons '* *) (cons 'quotient quotient)
              (cons 'remainder remainder) (cons '= =) (cons '< <)
              (cons '> >) (cons '<= <=) (cons '>= >=)
              (cons 'zero? zero?) (cons 'negative? negative?)
              (cons 'positive? positive?) (cons 'abs abs)
              (cons 'number->string number->string)
              (cons 'char->integer char->integer) (cons 'integer->char integer->char)
              (cons 'char=? char=?) (cons 'char<? char<?)
              (cons 'char>? char>?) (cons 'char<=? char<=?) (cons 'char>=? char>=?)
              (cons 'string-length string-length) (cons 'string-ref string-ref)
              (cons 'string=? string=?) (cons 'string<? string<?)
              (cons 'string-append string-append) (cons 'substring substring)
              (cons 'string->symbol string->symbol) (cons 'symbol->string symbol->string)
              (cons 'string->number string->number)
              (cons 'vector-length vector-length) (cons 'vector-ref vector-ref)
              (cons 'vector-set! vector-set!) (cons 'vector->list vector->list)
              (cons 'list->vector list->vector) (cons 'make-vector make-vector)
              (cons 'bytevector-length bytes-length)
              (cons 'bytevector-u8-ref bytes-ref)
              (cons 'bytevector-u8-set! bytes-set!)
              (cons 'make-bytevector make-bytes)
              (cons 'bytevector=? bytes=?)
              (cons 'box box) (cons 'unbox unbox) (cons 'set-box! set-box!)
              (cons 'error error) (cons 'void void)))])
    (add! (car pr) (cdr pr)))

  p)
