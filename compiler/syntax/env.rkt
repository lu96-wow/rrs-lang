#lang racket/base

;; 01 §6-§8: initial environment (core forms + P1 primitives) and the
;; scheme-profile primitive catalogue from 04 §6.3.

(provide
 core-form-tags
 core-form-binding?
 primitive-binding?
 primitive-id
 initial-lookup
 phase0-primitive-names
 p1-primitive-names
 pure-primitive?
 make-initial-env)

(require racket/set
         "../common/api.rkt"
         "./prelude.rkt")

(define core-form-tags
  '(module
    #%define-values #%define-syntaxes begin-for-syntax
    #%app #%datum #%top
    quote quote-syntax
    if begin lambda set!))

;; Core forms available while expanding a phase-1 transformer body.
(define phase1-core-form-tags
  '(#%define-values #%app #%datum #%top quote quote-syntax if begin lambda set!))

(define (core-form-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'core-form)))

(define (primitive-binding? b)
  (and (binding? b) (eq? (binding-kind b) 'primitive)))

(define (primitive-id b)
  (and (primitive-binding? b) (binding-payload b)))

;; The scheme-side primitive catalogue.  This is intentionally a flat
;; symbol set; signatures live in 04 §6.2 and will be consumed by the
;; type checker for `rt`, not by the scheme front end.
(define phase0-primitive-names
  '(;; predicates and equality
    pair? null? boolean? number? fixnum? char? string? symbol?
    vector? bytevector? procedure? box? record? eq? eqv? equal?
    ;; pairs and lists
    cons car cdr set-car! set-cdr! list? length list-ref list-tail
    append reverse
    ;; numbers (fixnum only)
    + - * quotient remainder = < > <= >= zero? negative? positive?
    abs number->string
    ;; characters
    char->integer integer->char char=? char<? char>? char<=? char>=?
    ;; strings
    string-length string-ref string=? string<? string-append substring
    string->symbol symbol->string string->number
    ;; symbols
    symbol? symbol->string string->symbol symbol=?
    ;; vectors
    make-vector vector-length vector-ref vector-set! vector-fill!
    vector->list list->vector
    ;; bytevectors
    make-bytevector bytevector-length bytevector-u8-ref
    bytevector-u8-set! bytevector=?
    ;; boxes
    box unbox set-box!
    ;; records
    make-S S-f S?
    ;; procedures
    procedure?
    ;; control
    capture-continuation resume-continuation call-with-prompt
    abort-to-prompt values
    ;; errors and I/O
    error write-char write-string newline))

;; P1 (01 §6.2), plus the P0 operations exposed to the boot layer.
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
    syntax-case-match syntax-case-ref syntax-case-template))

;; Conservative whitelist for 01 §9.4 pure-expression folding.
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
    (hash-set! phase0-value tag (binding 'core-form tag)))
  (for ([tag (in-list phase1-core-form-tags)])
    (hash-set! phase1-value tag (binding 'core-form tag)))
  (for ([id (in-list phase0-primitive-names)])
    (hash-set! phase0-value id (binding 'primitive id)))
  (for ([id (in-list (append p1-primitive-names phase0-primitive-names))])
    (hash-set! phase1-value id (binding 'primitive id)))
  (install-prelude-macros! phase0-macro phase1-macro)
  ;; Phase-1 variable used by syntax-case / with-syntax / syntax.
  (hash-set! phase1-value '#%syntax-case-bindings
             (binding 'variable '#%syntax-case-bindings))
  (hash 0 (hash 'value phase0-value 'type phase0-type 'macro phase0-macro)
        1 (hash 'value phase1-value 'type phase1-type 'macro phase1-macro)))

(define (initial-lookup env)
  (lambda (phase space sym)
    (define phase-tbl (hash-ref env phase #f))
    (define space-tbl (and phase-tbl (hash-ref phase-tbl space #f)))
    (and space-tbl (hash-ref space-tbl sym #f))))

