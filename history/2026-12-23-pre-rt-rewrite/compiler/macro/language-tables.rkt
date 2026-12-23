#lang racket/base

;; Single source for macro-language core tags and syntax-phase primitive names.
;;
;; `initial-env.rkt` uses these tables to install bindings; `phase-prims.rkt`
;; uses the primitive names to assert that its runtime implementation table has
;; no missing or extra entries.

(provide runtime-core-form-tags
         syntax-core-form-tags
         runtime-primitive-names
         syntax-primitive-names)

(define runtime-core-form-tags
  '(module begin require provide replace
    #%define-values #%define-syntaxes begin-for-syntax
    quote quote-syntax #%datum))

(define syntax-core-form-tags
  '(#%define-values #%app #%datum #%top
    quote quote-syntax if begin lambda set!
    #%letrec-values #%syntax-bindings syntax-rules
    #%string #%utf8 #%bytes #%vector))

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
    syntax-local-introduce syntax-local-context syntax-local-phase-level
    syntax-local-value generate-temporaries local-expand raise-syntax-error
    syntax-case-match syntax-case-ref syntax-case-template
    pair? null? boolean? number? fixnum? char? string? symbol?
    vector? bytevector? procedure? box?
    eq? eqv? equal? memq memv member assq assv assoc
    cons car cdr caar cadr cdar cddr
    caaar caadr cadar caddr cdaar cdadr cddar cdddr cadddr cddddr
    add1 sub1 not map filter apply even? odd? list* append*
    list list? vector length list-ref
    list-tail append reverse + - * quotient remainder = < > <= >=
    zero? negative? positive? abs number->string
    char->integer integer->char char=? char<? char>? char<=? char>=?
    string-length string-ref string=? string<? string-append substring
    string->symbol symbol->string string->number
    vector-length vector-ref vector-set! vector->list list->vector
    make-vector bytevector-length bytevector-u8-ref bytevector-u8-set!
    make-bytevector bytevector=? box unbox set-box! error void))
