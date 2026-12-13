#lang racket/base

;; Initial expansion environments.
;;
;; Phase 0 knows only the generic module protocol and macro-definition forms.
;; Language forms stay opaque in the syntax stream.
;;
;; Phase 1 is the macro language: Scheme-like core forms plus P1 primitives.

(provide core-form-tags
         phase1-core-form-tags
         core-form-tag
         make-initial-env
         initial-lookup
         phase0-primitive-names
         p1-primitive-names
         initial-env->spec
         core-form-binding?
         primitive-binding?
         transformer-binding?
         variable-binding?)

(require "../common/api.rkt"
         "binding.rkt"
         "context.rkt"
         "error.rkt"
         "phase1-prelude.rkt")

(define core-form-tags
  '(module
    begin
    require provide override
    layout-bind bind-rt-entry
    #%define-values #%define-syntaxes begin-for-syntax
    quote quote-syntax #%datum))

(define phase1-core-form-tags
  '(#%define-values
    #%app #%datum #%top
    quote quote-syntax
    if begin lambda set!
    #%letrec-values
    syntax-rules))

(define phase0-primitive-names '())

(define p1-primitive-names
  '(new-scope new-interned-scope add-scope flip-scope syntax-scopes
    resolve add-binding!
    syntax? identifier? syntax-e syntax->datum syntax->list
    syntax-srcloc syntax-property syntax-property-set datum->syntax
    free-identifier=? bound-identifier=?
    syntax-local-introduce
    syntax-local-context syntax-local-phase-level
    syntax-local-value
    generate-temporaries local-expand raise-syntax-error
    syntax-case-match syntax-case-ref syntax-case-template
    ;; ordinary values
    pair? null? boolean? number? fixnum? char? string? symbol?
    vector? bytevector? procedure? box?
    eq? eqv? equal? memv
    cons car cdr set-car! set-cdr!
    list list? vector length list-ref list-tail append reverse
    + - * quotient remainder = < > <= >= zero? negative? positive?
    abs number->string
    char->integer integer->char char=? char<? char>? char<=? char>=?
    string-length string-ref string=? string<? string-append substring
    string->symbol symbol->string string->number
    vector-length vector-ref vector-set! vector->list list->vector
    make-vector
    bytevector-length bytevector-u8-ref bytevector-u8-set!
    make-bytevector bytevector=?
    box unbox set-box!
    error))

;; Convert the expander's initial env into the explicit spec shape.  A partial
;; provide/import pass uses it only to explain why a prelude/core name is not a
;; module export.
(define (initial-env->spec env)
  (for*/fold ([acc empty-initial-env])
             ([phase (in-list '(0 1))]
              [space (in-list '(value type macro))])
    (define phase-tbl (hash-ref env phase (hash)))
    (define space-tbl (hash-ref phase-tbl space (hash)))
    (for/fold ([acc acc]) ([(sym b) (in-hash space-tbl)])
      (case (binding-kind b)
        [(core-form) (initial-env-add acc phase space sym 'core-form (binding-payload b))]
        [(primitive) (initial-env-add acc phase space sym 'primitive #f)]
        [else (initial-env-add acc phase space sym 'prelude #f)]))))

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))

(define (primitive-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'primitive)))

(define (transformer-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'transformer)))

(define (variable-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'variable)))

(define (core-form-tag b)
  (and (core-form-binding? b) (binding-payload b)))

;; ---------------------------------------------------------------------------
;; boot phase-0 macros

(define (form head args ctx)
  (datum->syntax ctx (cons head args)))

(define (introduced sym loc)
  (make-introduced-id sym loc))

(define (boot-define-syntax stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3) (identifier? (cadr e)))
    (raise-syntax-error 'define-syntax "expected (define-syntax name rhs)" stx))
  (define name (cadr e))
  (define rhs-forms (cddr e))
  (define rhs
    (cond
      [(null? rhs-forms)
       (raise-syntax-error 'define-syntax "missing transformer expression" stx)]
      [(null? (cdr rhs-forms)) (car rhs-forms)]
      [else (form (introduced 'begin (stx-srcloc stx)) rhs-forms stx)]))
  (form (introduced '#%define-syntaxes (stx-srcloc stx))
        (list (datum->syntax stx (list name)) rhs)
        stx))

(define (boot-define-syntax/override stx)
  (define e (syntax-list-elements stx))
  (unless (and e (>= (length e) 3))
    (raise-syntax-error 'define-syntax/override
                        "expected (define-syntax/override name rhs)" stx))
  (form (introduced 'override (stx-srcloc stx))
        (list (boot-define-syntax stx))
        stx))

;; ---------------------------------------------------------------------------
;; environments

(define (make-initial-env)
  (define phase0-value (make-hash))
  (define phase0-type (make-hash))
  (define phase0-macro (make-hash))
  (define phase1-value (make-hash))
  (define phase1-type (make-hash))
  (define phase1-macro (make-hash))

  (for ([tag (in-list core-form-tags)])
    (hash-set! phase0-value tag (make-binding 'core-form tag)))
  (for ([tag (in-list phase1-core-form-tags)])
    (hash-set! phase1-value tag (make-binding 'core-form tag)))
  (for ([id (in-list phase0-primitive-names)])
    (hash-set! phase0-value id (make-binding 'primitive id)))
  (for ([id (in-list p1-primitive-names)])
    (hash-set! phase1-value id (make-binding 'primitive id)))

  (for ([(name t) (in-hash phase1-prelude-macros)])
    (hash-set! phase1-macro name (make-binding 'transformer t)))

  (hash-set! phase1-value '#%syntax-case-bindings
             (make-binding 'variable '#%syntax-case-bindings))

  (hash-set! phase0-macro 'define-syntax
             (make-binding 'transformer boot-define-syntax))
  (hash-set! phase0-macro 'define-syntax/override
             (make-binding 'transformer boot-define-syntax/override))

  (hash 0 (hash 'value phase0-value 'type phase0-type 'macro phase0-macro)
        1 (hash 'value phase1-value 'type phase1-type 'macro phase1-macro)))

(define (initial-lookup env)
  (lambda (phase space sym)
    (define phase-tbl (hash-ref env phase #f))
    (define space-tbl (and phase-tbl (hash-ref phase-tbl space #f)))
    (and space-tbl (hash-ref space-tbl sym #f))))
