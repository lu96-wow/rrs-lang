#lang racket/base
(require "../types/api.rkt")

;; Phase-1 primitive procedures.
;;
;; Trunk: make-phase1-primitives builds one hash and delegates to three
;; groups: P0 scope operations, P1 syntax operations, and ordinary value
;; operations used by macro code.
;;
;; The table is intentionally independent of the phase-1 lexical frame: P1
;; operations read the current expander context from
;; `current-expansion-context`.

(provide make-phase1-primitives)

(require "../common/api.rkt"
         "../common/api.rkt"
         "initial-env.rkt"
         "expand.rkt"
         "phase1-env.rkt"
         "../common/api.rkt"
         "syntax-rules.rkt")

(define temp-counter 0)
(define (next-temp-symbol)
  (begin0 (string->symbol (format "t~a" temp-counter))
          (set! temp-counter (add1 temp-counter))))

(define (require-expansion-context)
  (or (current-expansion-context)
      (error 'syntax-local "no active expansion context")))

(define (make-phase1-primitives)
  (define primitives (make-hash))
  (define (add-primitive! name proc)
    (hash-set! primitives name proc))
  (install-p0-primitives! add-primitive!)
  (install-p1-primitives! add-primitive!)
  (install-value-primitives! add-primitive!)
  primitives)

;; ---------------------------------------------------------------------------
;; P0: scope / binding operations (01 §6.1)

(define (install-p0-primitives! add-primitive!)
  (add-primitive! 'new-scope (lambda (kind) (new-scope kind)))
  (add-primitive! 'add-scope (lambda (s sc) (add-syntax-scope s sc)))
  (add-primitive! 'flip-scope (lambda (s sc) (flip-syntax-scope s sc)))
  (add-primitive! 'syntax-scopes (lambda (s) (stx-scopes s)))
  (add-primitive! 'resolve
                  (lambda (s [phase #f] [space 'value])
                    (define ctx (require-expansion-context))
                    (resolve s (or phase (ectx-phase ctx)) space
                             (initial-lookup (ectx-env ctx)))))
  (add-primitive! 'add-binding!
                  (lambda (scopes space sym b [phase 0] [override? #f])
                    (add-binding! scopes space sym b phase override?))))

;; ---------------------------------------------------------------------------
;; P1: syntax operations for macro authors (01 §6.2)

(define (install-p1-primitives! add-primitive!)
  (add-primitive! 'syntax? stx?)
  (add-primitive! 'identifier? identifier?)
  (add-primitive! 'syntax-e stx-e)
  (add-primitive! 'syntax->datum stx->datum)
  (add-primitive! 'syntax->list stx->list)
  (add-primitive! 'syntax-srcloc stx-srcloc)
  (add-primitive! 'syntax-property
                  (lambda (s key [default #f]) (stx-property s key default)))
  (add-primitive! 'syntax-property-set
                  (lambda (s key value) (stx-property-set s key value)))
  (add-primitive! 'datum->syntax
                  (lambda (ctx d) (datum->syntax ctx d)))
  (add-primitive! 'free-identifier=?
                  (lambda (a b [space 'all])
                    (define ctx (require-expansion-context))
                    (free-identifier=? a b (ectx-phase ctx) space
                                       (initial-lookup (ectx-env ctx)))))
  (add-primitive! 'bound-identifier=? bound-identifier=?)
  (add-primitive! 'syntax-local-introduce
                  (lambda (s)
                    ;; Racket flips the whole current introduction context.
                    (for/fold ([s s])
                              ([sc (in-list (current-introduction-scopes))])
                      (flip-syntax-scope s sc))))
  (add-primitive! 'syntax-local-context
                  (lambda ()
                    (define ctx (require-expansion-context))
                    (case (ectx-context ctx)
                      [(top) 'top-level]
                      [else (ectx-context ctx)])))
  (add-primitive! 'syntax-local-phase-level
                  (lambda ()
                    (define ctx (current-expansion-context))
                    (if ctx (ectx-phase ctx) 0)))
  (add-primitive! 'syntax-local-value
                  (lambda (id [phase #f])
                    (define ctx (require-expansion-context))
                    (define ph (or phase (ectx-phase ctx)))
                    (define b (resolve id ph 'macro
                                       (initial-lookup (ectx-env ctx))))
                    (cond
                      [(eq? b 'ambiguous)
                       (raise-syntax-error 'syntax-local-value
                                           "ambiguous identifier" id)]
                      [(not b)
                       (raise-syntax-error 'syntax-local-value
                                           "unbound identifier" id)]
                      [(eq? (binding-kind b) 'transformer)
                       (define p (binding-payload b))
                       (if (and (pair? p) (module-symbol? (car p)) (procedure? (cdr p)))
                           (cdr p)
                           p)]
                      [else
                       (raise-syntax-error 'syntax-local-value
                                           "not a transformer" id)])))
  (add-primitive! 'generate-temporaries
                  (lambda (ids)
                    (define lst (stx->list ids))
                    (unless lst
                      (raise-argument-error 'generate-temporaries "list of syntax" ids))
                    (define fresh (new-scope 'macro))
                    (cond
                      [(null? lst)
                       (make-syntax-list '() (stx-srcloc ids) (stx-scopes ids))]
                      [else
                       (make-syntax-list
                        (for/list ([id (in-list lst)])
                          (add-syntax-scope
                           (datum->syntax id (next-temp-symbol))
                           fresh))
                        (stx-srcloc (car lst))
                        (stx-scopes (car lst)))])))
  (add-primitive! 'local-expand
                  (lambda (id ctx)
                    (define base (require-expansion-context))
                    (define ctx*
                      (cond
                        [(not ctx) base]
                        [(ectx? ctx) ctx]
                        [(memq ctx '(expression module top-level top))
                         (struct-copy ectx base
                                      [context (if (eq? ctx 'top-level)
                                                   'top
                                                   ctx)])]
                        [else
                         (raise-argument-error
                          'local-expand
                          "(or/c #f ectx? 'expression 'module 'top-level)"
                          ctx)]))
                    (local-expand id ctx*)))
  (add-primitive! 'raise-syntax-error
                  (lambda (who msg stx) (raise-syntax-error who msg stx)))
  ;; Boot helpers used by the phase-1 `syntax-rules` / `syntax-case` macros.
  (add-primitive! 'syntax-rules-impl make-syntax-rules-transformer)
  (add-primitive! 'syntax-case-match match-syntax)
  (add-primitive! 'syntax-case-ref
                  (lambda (bindings sym)
                    (define p (assq sym bindings))
                    (if p
                        (cdr p)
                        (error 'syntax-case-ref
                               "unbound pattern variable: ~a" sym))))
  (add-primitive! 'syntax-case-template expand-template))

;; ---------------------------------------------------------------------------
;; ordinary value operations

(define (install-value-primitives! add-primitive!)
  ;; predicates / equality
  (for ([p (in-list (list (cons 'pair? pair?)
                          (cons 'null? null?)
                          (cons 'boolean? boolean?)
                          (cons 'number? number?)
                          (cons 'fixnum? fixnum?)
                          (cons 'char? char?)
                          (cons 'string? string?)
                          (cons 'symbol? symbol?)
                          (cons 'vector? vector?)
                          (cons 'bytevector? bytes?)
                          (cons 'procedure? procedure?)
                          (cons 'box? box?)))])
    (add-primitive! (car p) (cdr p)))
  (add-primitive! 'record? (lambda (v) #f))
  (for ([p (in-list (list (cons 'eq? eq?)
                          (cons 'eqv? eqv?)
                          (cons 'equal? equal?)))])
    (add-primitive! (car p) (cdr p)))

  ;; pairs / lists
  (for ([p (in-list (list (cons 'cons cons)
                          (cons 'car car)
                          (cons 'cdr cdr)
                          (cons 'list? list?)
                          (cons 'length length)
                          (cons 'list-ref list-ref)
                          (cons 'list-tail list-tail)
                          (cons 'append append)
                          (cons 'reverse reverse)))])
    (add-primitive! (car p) (cdr p)))

  ;; numbers
  (for ([p (in-list (list (cons '+ +)
                          (cons '- -)
                          (cons '* *)
                          (cons 'quotient quotient)
                          (cons 'remainder remainder)
                          (cons '= =)
                          (cons '< <)
                          (cons '> >)
                          (cons '<= <=)
                          (cons '>= >=)
                          (cons 'zero? zero?)
                          (cons 'negative? negative?)
                          (cons 'positive? positive?)
                          (cons 'abs abs)
                          (cons 'number->string number->string)))])
    (add-primitive! (car p) (cdr p)))

  ;; chars
  (for ([p (in-list (list (cons 'char->integer char->integer)
                          (cons 'integer->char integer->char)
                          (cons 'char=? char=?)
                          (cons 'char<? char<?)
                          (cons 'char>? char>?)
                          (cons 'char<=? char<=?)
                          (cons 'char>=? char>=?)))])
    (add-primitive! (car p) (cdr p)))

  ;; strings / symbols
  (for ([p (in-list (list (cons 'string-length string-length)
                          (cons 'string-ref string-ref)
                          (cons 'string=? string=?)
                          (cons 'string<? string<?)
                          (cons 'string-append string-append)
                          (cons 'substring substring)
                          (cons 'string->symbol string->symbol)
                          (cons 'symbol->string symbol->string)
                          (cons 'string->number string->number)))])
    (add-primitive! (car p) (cdr p)))
  (add-primitive! 'symbol=? (lambda (a b) (eq? a b)))

  ;; vectors
  (add-primitive! 'make-vector (lambda (n [v 0]) (make-vector n v)))
  (for ([p (in-list (list (cons 'vector-length vector-length)
                          (cons 'vector-ref vector-ref)
                          (cons 'vector-set! vector-set!)
                          (cons 'vector-fill! vector-fill!)
                          (cons 'vector->list vector->list)
                          (cons 'list->vector list->vector)))])
    (add-primitive! (car p) (cdr p)))

  ;; bytevectors
  (add-primitive! 'make-bytevector (lambda (n [v 0]) (make-bytes n v)))
  (for ([p (in-list (list (cons 'bytevector-length bytes-length)
                          (cons 'bytevector-u8-ref bytes-ref)
                          (cons 'bytevector-u8-set! bytes-set!)
                          (cons 'bytevector=? bytes=?)))])
    (add-primitive! (car p) (cdr p)))

  ;; boxes / control / I/O
  (for ([p (in-list (list (cons 'box box)
                          (cons 'unbox unbox)
                          (cons 'set-box! set-box!)))])
    (add-primitive! (car p) (cdr p)))
  (add-primitive! 'values (lambda (v) v))
  (add-primitive! 'error (lambda (s) (error 'scheme "~a" s)))
  (add-primitive! 'write-char (lambda (c) (display c) (void)))
  (add-primitive! 'write-string (lambda (s) (display s) (void)))
  (add-primitive! 'newline (lambda () (newline) (void))))
