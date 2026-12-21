#lang racket/base

;; Initial expansion environments.
;;
;; The runtime phase knows only the generic module protocol and
;; macro-definition forms.  Language forms stay opaque in the syntax stream.
;;
;; The syntax phase is the macro language: Scheme-like core forms plus phase
;; primitives.

(provide runtime-core-form-tags
         syntax-core-form-tags
         core-form-tag
         make-initial-env
         initial-lookup
         runtime-primitive-names
         syntax-primitive-names
         initial-env->spec
         core-form-binding?
         primitive-binding?
         transformer-binding?
         variable-binding?)

(require "../common/api.rkt"
         "initial-binding.rkt"
         "context.rkt"
         "../common/error.rkt"
         "phase-prelude.rkt")

(define runtime-core-form-tags
  '(module
    begin
    require provide replace
    #%define-values #%define-syntaxes begin-for-syntax
    quote quote-syntax #%datum))

(define syntax-core-form-tags
  '(#%define-values
    #%app #%datum #%top
    quote quote-syntax
    if begin lambda set!
    #%letrec-values
    syntax-rules))

(define runtime-primitive-names '())

(define syntax-primitive-names
  '(new-scope new-interned-scope add-scope flip-scope
    resolve add-binding!
    syntax? identifier? syntax-e syntax->datum syntax->list
    syntax-pair? syntax-null? syntax-list? syntax-nil? syntax-end?
    syntax-car syntax-cdr syntax-elements
    syntax-scopes syntax-srcloc syntax-props
    make-syntax make-syntax-list make-syntax-nil
    make-form-syntax make-introduced-id make-introduced-form
    empty-scope-set
    syntax-property syntax-property-set syntax-track-origin datum->syntax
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
    error void))

;; Convert the expander's initial env into the explicit spec shape.  A partial
;; provide/import pass uses it only to explain why a prelude/core name is not a
;; module export.
(define (initial-env->spec env)
  (for*/fold ([acc empty-initial-env])
             ([phase (in-list (list phase-runtime phase-syntax))]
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
;; boot macros at phase-runtime

(define (make-form-with-template head args template)
  (datum->syntax template (cons head args)))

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
      [else (make-form-with-template (make-introduced-id 'begin (stx-srcloc stx))
                                       rhs-forms stx)]))
  (make-form-with-template (make-introduced-id '#%define-syntaxes (stx-srcloc stx))
                           (list (datum->syntax stx (list name)) rhs)
                           stx))

;; ---------------------------------------------------------------------------
;; environments

(define (make-initial-env)
  (define runtime-value (make-hash))
  (define runtime-type (make-hash))
  (define runtime-macro (make-hash))
  (define syntax-value (make-hash))
  (define syntax-type (make-hash))
  (define syntax-macro (make-hash))

  (for ([tag (in-list runtime-core-form-tags)])
    (hash-set! runtime-value tag (make-binding 'core-form tag)))
  (for ([tag (in-list syntax-core-form-tags)])
    (hash-set! syntax-value tag (make-binding 'core-form tag)))
  (for ([id (in-list runtime-primitive-names)])
    (hash-set! runtime-value id (make-binding 'primitive id)))
  (for ([id (in-list syntax-primitive-names)])
    (hash-set! syntax-value id (make-binding 'primitive id)))

  (for ([(name t) (in-hash phase-prelude-macros)])
    (hash-set! syntax-macro name
               (make-binding 'transformer t
                             (hname 'macro
                                    (list 'syntax-prelude name)
                                    name))))

  (hash-set! syntax-value '#%syntax-case-bindings
             (make-binding 'variable '#%syntax-case-bindings))

  (hash-set! runtime-macro 'define-syntax
             (make-binding 'transformer boot-define-syntax
                           (hname 'macro 'boot-define-syntax 'define-syntax)))

  (hash phase-runtime
        (hash 'value runtime-value 'type runtime-type 'macro runtime-macro)
        phase-syntax
        (hash 'value syntax-value 'type syntax-type 'macro syntax-macro)))

(define (initial-lookup env)
  (lambda (phase space sym)
    (define phase-tbl (hash-ref env phase #f))
    (define space-tbl (and phase-tbl (hash-ref phase-tbl space #f)))
    (and space-tbl (hash-ref space-tbl sym #f))))
