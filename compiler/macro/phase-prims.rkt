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
         "syntax-rules.rkt"
         "language-tables.rkt")

(define-runtime-path expand-path "expand.rkt")

(define (require-context)
  (or (current-expansion-context)
      (error 'syntax-local "no active expansion context")))

(define (context-world)
  (ectx-world (require-context)))

(define (flip-current-intro s)
  (for/fold ([s s]) ([sc (in-list (current-introduction-scopes))])
    (flip-syntax-scope s sc)))

(define (make-phase-primitives)
  (define p (make-hash))
  (define (add! name proc) (hash-set! p name proc))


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
  (add! 'make-syntax (lambda (e scopes loc [props (hash)]) (stx e scopes loc props)))
  (add! 'make-syntax-list (lambda (elems loc scopes [props (hash)]) (syntax-list-rebuild elems loc scopes props)))
  (add! 'make-syntax-nil make-syntax-nil)
  (add! 'make-form-syntax make-form-syntax)
  (add! 'make-introduced-id make-introduced-id)
  (add! 'make-introduced-form make-introduced-form)
  (add! 'empty-scope-set empty-scope-set)
  (add! 'syntax-property syntax-property)
  (add! 'syntax-property-set syntax-property-set)
  (add! 'syntax-track-origin
        (lambda (new old [id #f])
          (if id
              (stx-track-origin new old id)
              (stx-track-origin new old))))
  (add! 'datum->syntax (lambda (ctx d) (datum->syntax/context ctx d)))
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
        (lambda ()
          (define ctx (require-context))
          (case (ectx-phase ctx)
            [(runtime) 0]
            [(syntax) 1]
            [(meta-syntax) 2]
            [else 0])))
  (add! 'syntax-local-value
        (lambda (id [failure-thunk #f] [intdefs #f])
          (when intdefs
            (raise-syntax-error 'syntax-local-value
                                "internal-definition contexts are not supported"
                                id))
          (define ctx (require-context))
          (define id* (flip-current-intro id))
          (define ph (ectx-phase ctx))
          (define b (resolve (ectx-world ctx) id* ph 'macro
                             (initial-lookup (ectx-env ctx))))
          (cond
            [(eq? b 'ambiguous)
             (raise-syntax-error 'syntax-local-value "ambiguous identifier" id)]
            [(not b)
             (cond
               [(not failure-thunk)
                (raise-syntax-error 'syntax-local-value "unbound identifier" id)]
               [(procedure? failure-thunk) (failure-thunk)]
               [else failure-thunk])]
            [(eq? (binding-kind b) 'transformer)
             (define payload (binding-payload b))
             (if (and (pair? payload) (procedure? (cdr payload)))
                 (cdr payload)
                 payload)]
            [else
             (raise-syntax-error 'syntax-local-value
                                 "identifier is bound but not a syntax transformer"
                                 id)])))
  (add! 'generate-temporaries
        (lambda (ids)
          (define lst
            (cond
              [(stx? ids)
               (or (stx->list ids)
                   (raise-syntax-error 'generate-temporaries
                                       "expected a list of identifiers" ids))]
              [(list? ids) ids]
              [else
               (raise-syntax-error 'generate-temporaries
                                   "expected a list of identifiers"
                                   (if (stx? ids) ids (datum->syntax ids)))]))
          (unless (andmap identifier? lst)
            (raise-syntax-error 'generate-temporaries
                                "expected identifiers"
                                (if (stx? ids) ids (datum->syntax ids))))
          (for/list ([id (in-list lst)])
            ;; Each temporary gets an independent scope so even identical
            ;; input names produce non-bound-identifier=? results.
            (define fresh (new-scope (context-world) 'macro))
            (define base (datum->syntax/context id (stx-e id)))
            (add-syntax-scope base fresh))))
  (add! 'local-expand
        (lambda (id [ctx* 'expression] [stop-ids #f] [intdefs #f])
          (when intdefs
            (raise-syntax-error 'local-expand
                                "internal-definition contexts are not supported"
                                id))
          (unless (or (not stop-ids)
                      (and (list? stop-ids)
                           (andmap identifier? stop-ids)))
            (raise-argument-error 'local-expand
                                  "(or/c (listof identifier?) #f)"
                                  stop-ids))
          (define expand (dynamic-require expand-path 'local-expand))
          (define base (require-context))
          (define ctx
            (cond
              [(ectx? ctx*) ctx*]
              [else
               (define context
                 (case ctx*
                   [(expression) 'expression]
                   [(module module-begin) 'module]
                   [(top-level top) 'top]
                   [else (error 'local-expand "bad context: ~a" ctx*)]))
               (make-ectx (ectx-world base)
                          (ectx-env base)
                          #:phase (ectx-phase base)
                          #:context context
                          #:phase-env (ectx-phase-env base)
                          #:intro (ectx-intro base)
                          #:only-immediate? (ectx-only-immediate? base)
                          #:syntax-pvars (ectx-syntax-pvars base))]))
          (define input (flip-current-intro id))
          (define output (expand input ctx stop-ids))
          (flip-current-intro output)))
  (add! 'raise-syntax-error
        (lambda (who msg form) (raise-syntax-error who msg form)))

  ;; Boot helpers for syntax-rules / syntax-case.
  (add! 'syntax-case-match match-syntax)
  (add! 'syntax-case-ref
        (lambda (bindings key)
          (cond
            [(vector? bindings) (vector-ref bindings key)]
            [else
             (define p (assq key bindings))
             (if p
                 (cdr p)
                 (error 'syntax-case-ref "unbound pattern variable: ~a" key))])))
  (add! 'syntax-case-template expand-template)

  ;; ordinary values
  (for ([pr (in-list
             (list
              (cons 'pair? pair?) (cons 'null? null?)
              (cons 'boolean? boolean?) (cons 'number? number?)
              (cons 'fixnum? fixnum?) (cons 'char? char?)
              (cons 'string? string?) (cons 'symbol? symbol?)
              (cons 'vector? vector?) (cons 'bytevector? bytes?)
              (cons 'procedure? procedure?) (cons 'box? box?)
              (cons 'eq? eq?) (cons 'eqv? eqv?) (cons 'equal? equal?)
              (cons 'memq memq) (cons 'memv memv) (cons 'member member)
              (cons 'assq assq) (cons 'assv assv) (cons 'assoc assoc)
              (cons 'cons cons) (cons 'list list) (cons 'vector vector)
              (cons 'car car) (cons 'cdr cdr)
              (cons 'caar caar) (cons 'cadr cadr)
              (cons 'cdar cdar) (cons 'cddr cddr)
              (cons 'caaar caaar) (cons 'caadr caadr)
              (cons 'cadar cadar) (cons 'caddr caddr)
              (cons 'cdaar cdaar) (cons 'cdadr cdadr)
              (cons 'cddar cddar) (cons 'cdddr cdddr)
              (cons 'cadddr cadddr) (cons 'cddddr cddddr)
              (cons 'add1 add1) (cons 'sub1 sub1) (cons 'not not)
              (cons 'map map) (cons 'filter filter) (cons 'apply apply)
              (cons 'even? even?) (cons 'odd? odd?)
              (cons 'list* list*) (cons 'append* append*)
              (cons 'list? list?) (cons 'length length)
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

  ;; Keep language-tables.rkt and the runtime implementation in lockstep.
  (define expected (sort syntax-primitive-names symbol<?))
  (define actual (sort (hash-keys p) symbol<?))
  (unless (equal? expected actual)
    (error 'make-phase-primitives
           "syntax primitive table mismatch: expected ~s, got ~s"
           expected actual))
  p)
