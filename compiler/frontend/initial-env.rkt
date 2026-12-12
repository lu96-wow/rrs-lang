#lang racket/base
(require "../types/api.rkt")

;; 0019 three-stream front end: language-neutral initial environment.
;;
;; Phase 0 knows only the generic module protocol and the macro forms.  It does
;; not know `define-var`, `lambda`, `region`, `label`, or any other language
;; form; those stay in the syntax stream for the language consumers.
;;
;; Phase 1 is the macro-language environment: it keeps the Scheme-like core
;; forms and P1/P0 primitives used to write transformers.

(provide
 core-form-tags
 phase1-core-form-tags
 core-form-binding?
 primitive-binding?
 primitive-id
 initial-lookup
 phase0-primitive-names
 p1-primitive-names
 pure-primitive?
 make-initial-env)

(require "../common/api.rkt"
         "boot-prelude.rkt")

;; Phase-0 generic forms.  These are the only forms the common expander
;; interprets; everything else is either a macro or opaque syntax.
(define core-form-tags
  '(module
    begin
    require provide override
    layout-bind bind-rt-entry
    #%define-syntaxes begin-for-syntax
    quote quote-syntax #%datum))

;; Core forms available while expanding a phase-1 transformer body.
(define phase1-core-form-tags
  '(#%define-values #%app #%datum #%top quote quote-syntax if begin lambda set!))

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))

(define (primitive-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'primitive)))

(define (primitive-id b)
  (and (primitive-binding? b) (binding-payload b)))

;; The macro language is intentionally Scheme-like.  These names are only
;; installed at phase 1, not in user modules.
(define phase0-primitive-names '())

(define p1-primitive-names
  '(new-scope add-scope flip-scope syntax-scopes
    resolve add-binding!
    syntax? identifier? syntax-e syntax->datum syntax->list
    syntax-srcloc syntax-property syntax-property-set datum->syntax
    free-identifier=? bound-identifier=?
    syntax-local-introduce
    syntax-local-context syntax-local-phase-level
    syntax-local-value
    generate-temporaries local-expand raise-syntax-error
    syntax-rules-impl
    syntax-case-match syntax-case-ref syntax-case-template
    ;; ordinary values used by macro code
    pair? null? boolean? number? fixnum? char? string? symbol?
    vector? bytevector? procedure? box?
    eq? eqv? equal?
    cons car cdr set-car! set-cdr!
    list? length list-ref list-tail append reverse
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

(define pure-primitive-table
  (make-hash
   (for/list ([id (in-list
                   '(+ - * quotient remainder = < > <= >=
                     zero? negative? positive? abs
                     boolean? number? fixnum? char?
                     char->integer integer->char
                     char=? char<? char>? char<=? char>=?
                     eq? eqv? equal?
                     pair? null? symbol? string? vector? bytevector?
                     car cdr list? length list-ref list-tail
                     symbol->string symbol=? string-length string-ref
                     string=? string<? substring
                     vector-length vector-ref bytevector-length
                     bytevector-u8-ref))])
             (cons id #t))))

(define (pure-primitive? id)
  (and (symbol? id) (hash-ref pure-primitive-table id #f)))

;; phase -> space -> sym -> binding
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
  (install-prelude-macros! phase0-macro phase1-macro)
  ;; Phase-1 variable used by syntax-case / with-syntax / syntax.
  (hash-set! phase1-value '#%syntax-case-bindings
             (make-binding 'variable '#%syntax-case-bindings))
  (hash 0 (hash 'value phase0-value 'type phase0-type 'macro phase0-macro)
        1 (hash 'value phase1-value 'type phase1-type 'macro phase1-macro)))

(define (initial-lookup env)
  (lambda (phase space sym)
    (define phase-tbl (hash-ref env phase #f))
    (define space-tbl (and phase-tbl (hash-ref phase-tbl space #f)))
    (and space-tbl (hash-ref space-tbl sym #f))))
