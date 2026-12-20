#lang racket/base

;; Function-level lowering for module functions, closure lambdas, and
;; case-lambda clause functions.
;;
;; Each core function gets its formal slots/params, a live environment binding
;; those keys, lowered body instructions, and a single return terminator.

(provide lower-function
         lower-closure-fun
         lower-case-lambda-funs
         finish-core-fun!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../datum.rkt"
         "../names.rkt"
         "../closure.rkt"
         "state.rkt"
         "../meta.rkt"
         "expr.rkt")

(define (finish-core-fun! st label name params ret meta src)
  (unless (eq? ret terminated)
    (emit-term! st 'ret #f ret))
  (define blocks (reverse (lstate-blocks-rev st)))
  (make-core-fun label name params val-type
                 (reverse (lstate-vregs-rev st))
                 (reverse (lstate-slots-rev st))
                 'entry blocks src meta))

(define (lower-function ctx fun boundaries constant-labels)
  (define fun-label (scheme-fun-label fun))
  (define st (make-lstate fun-label boundaries constant-labels))
  (define formals (scheme-fun-formals fun))
  (define slots
    (for/list ([f (in-list formals)])
      (define slot (new-slot! st 'value (symbol->string (scheme-formal-name f))))
      (cons f slot)))
  (define params
    (for/list ([p (in-list slots)]) (make-core-param (cdr p))))
  (define bindings
    (for/list ([p (in-list slots)])
      (define f (car p))
      (define slot (cdr p))
      (define key (scheme-formal-key f))
      (cons key (bind-loc! ctx st key slot))))
  (define result (lower-expr! ctx bindings st (scheme-fun-body fun) #:tail? #t))
  (finish-core-fun! st fun-label (scheme-fun-name fun) params result
               (make-core-scheme-meta (length params) 0 '())
               (scheme-fun-src fun)))

;; Shared lowering for expression lambdas and case-lambda clause functions.
;; Clause functions use the same hidden env key order as their owning case
;; closure, so app's sequential free-value copy fills every clause uniformly.
(define (lower-lambda-fun ctx lam label free-keys flags boundaries
                          constant-labels name src)
  (define st (make-lstate label boundaries constant-labels))
  (define formals (s-lambda-formals lam))
  (define rest-formal (s-lambda-rest-formal lam))
  (define required-slots
    (for/list ([f (in-list formals)])
      (define slot (new-slot! st 'value (symbol->string (scheme-formal-name f))))
      (cons f slot)))
  (define rest-slot-entry
    (and rest-formal
         (let ([slot (new-slot! st 'value
                                (symbol->string
                                 (scheme-formal-name rest-formal)))])
           (cons rest-formal slot))))
  ;; User parameter slots are required formals followed by the rest-list slot
  ;; (when present); hidden env slots follow.
  (define user-slots
    (append required-slots
            (if rest-slot-entry (list rest-slot-entry) '())))
  (define env-slots
    (for/list ([key (in-list free-keys)])
      (define slot (new-slot! st 'value "env"))
      (cons key slot)))
  (define params
    (for/list ([p (in-list (append user-slots env-slots))])
      (make-core-param (cdr p))))
  (define user-bindings
    (for/list ([p (in-list user-slots)])
      (define f (car p))
      (define slot (cdr p))
      (define key (scheme-formal-key f))
      (cons key (bind-loc! ctx st key slot))))
  (define env-bindings
    (for/list ([p (in-list env-slots)])
      (define key (car p))
      (define slot (cdr p))
      ;; Hidden env slots already carry the box pointer for boxed free keys.
      (cons key (if (closure-boxed? ctx key)
                    (list 'box slot)
                    (list 'value slot)))))
  (define bindings (append user-bindings env-bindings))
  (define result (lower-expr! ctx bindings st (s-lambda-body lam) #:tail? #t))
  ;; Rest formals need the generalized code-desc arity metadata.  Case-lambda
  ;; clauses already carry an explicit (arity rest N) flag from the caller.
  (define flags*
    (if (and rest-formal
             (not (and (list? flags) (assq 'arity flags))))
        (append flags (list (list 'arity 'rest (length formals))))
        flags))
  (finish-core-fun! st label name params result
               (make-core-scheme-meta (length user-slots) (length free-keys)
                                      flags*)
               src))

(define (lower-closure-fun ctx entry boundaries constant-labels)
  (define lam (lambda-entry-node entry))
  (define info (lambda-entry-info entry))
  (lower-lambda-fun ctx lam (lambda-info-label info)
                    (lambda-info-free-keys info) '()
                    boundaries constant-labels
                    'lambda (s-lambda-src lam)))

(define (lower-case-lambda-funs ctx entry boundaries constant-labels)
  (define info (case-lambda-entry-info entry))
  (define case-label (case-lambda-info-label info))
  (define free-keys (case-lambda-info-free-keys info))
  (for/list ([clause (in-list (case-lambda-info-clauses info))])
    (define lam (case-clause-info-node clause))
    (define label (case-clause-info-label clause))
    (define arity (case-clause-info-arity clause))
    (define index (case-clause-info-index clause))
    ;; The flags carry the owner case-desc group and entry order for rodata
    ;; emission in scheme-data.rkt.
    (define rest? (case-clause-info-rest? clause))
    (define flags
      (append
       (list (list 'case-lambda case-label index arity (if rest? 1 0)))
       (if rest? (list (list 'arity 'rest arity)) '())))
    (lower-lambda-fun ctx lam label free-keys flags
                      boundaries constant-labels
                      (list 'case-lambda index) (s-lambda-src lam))))
