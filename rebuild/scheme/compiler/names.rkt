#lang racket/base

;; Scheme binding payloads and primitive table (pure printable data).

(provide add-scope-to-syntax
         make-scheme-fun-binding scheme-fun-binding?
         scheme-fun-binding-label
         make-scheme-boundary-binding scheme-boundary-binding?
         scheme-boundary-binding-key scheme-boundary-binding-entry
         make-scheme-global-binding scheme-global-binding?
         scheme-global-binding-label
         make-scheme-local-binding scheme-local-binding?
         scheme-local-binding-key
         make-scheme-record-binding scheme-record-binding?
         scheme-record-binding-key scheme-record-binding-type-code
         scheme-record-binding-fields
         scheme-primitive?
         scheme-primitive-arity
         scheme-primitive-arity-spec
         scheme-primitive-arity-ok?
         scheme-primitive-arity-label
         scheme-control-primitive?
         scheme-symbol-primitive?
         scheme-object-primitive?
         scheme-fun-label-for
         scheme-fun-value-label
         scheme-prim-value-label
         scheme-prim-helper-label
         scheme-module-key
         scheme-module-init-label
         scheme-top-expr-label
         scheme-start-label
         scheme-symbol-intern-table-label
         scheme-boundary-state-cell-label
         scheme-symbol-intern-table-capacity
         scheme-symbol-intern-table-size
         scheme-imm-false scheme-imm-true scheme-imm-null
         scheme-imm-eof scheme-imm-undefined scheme-imm-unspecified
         scheme-tag-fixnum scheme-tag-char scheme-tag-immediate)

(require "../../rt/compiler/common/api.rkt")

(define (add-scope-to-syntax s sc)
  (define (walk x)
    (define e (stx-e x))
    (define e*
      (cond
        [(pair? e) (cons (walk (car e)) (walk (cdr e)))]
        [(vector? e) (for/vector ([y (in-vector e)]) (walk y))]
        [else e]))
    (stx e* (scope-set-add (stx-scopes x) sc) (stx-srcloc x) (stx-props x)))
  (walk s))

(define (make-scheme-fun-binding key label)
  (list 'scheme-fun-binding key label))
(define (scheme-fun-binding? x) (tagged-list? x 'scheme-fun-binding))
(define (scheme-fun-binding-label x) (list-ref x 2))

;; Boundary function import: `entry` is the rt boundary-entry name symbol.
(define (make-scheme-boundary-binding key entry)
  (list 'scheme-boundary-binding key entry))
(define (scheme-boundary-binding? x)
  (tagged-list? x 'scheme-boundary-binding))
(define (scheme-boundary-binding-key x) (list-ref x 1))
(define (scheme-boundary-binding-entry x) (list-ref x 2))

(define (make-scheme-global-binding key label)
  (list 'scheme-global-binding key label))
(define (scheme-global-binding? x) (tagged-list? x 'scheme-global-binding))
(define (scheme-global-binding-label x) (list-ref x 2))

(define (make-scheme-local-binding key)
  (list 'scheme-local-binding key))
(define (scheme-local-binding? x) (tagged-list? x 'scheme-local-binding))
(define (scheme-local-binding-key x) (list-ref x 1))

;; Type-space binding payload for user records (`define-struct`).
(define (make-scheme-record-binding key type-code fields)
  (list 'scheme-record-binding key type-code fields))
(define (scheme-record-binding? x)
  (tagged-list? x 'scheme-record-binding))
(define (scheme-record-binding-key x) (list-ref x 1))
(define (scheme-record-binding-type-code x) (list-ref x 2))
(define (scheme-record-binding-fields x) (list-ref x 3))

(define (scheme-module-key path name)
  (list 'scheme-module-ref path name))

(define (scheme-fun-label-for path name)
  (append (module-path-list path) (list name)))

;; Hidden global cell caching the first-class closure object for a module
;; function label.  Deterministic across modules so every reference sees the
;; same procedure object.
(define (scheme-fun-value-label fun-label)
  (append '(%scheme-runtime fun-value) fun-label))

;; Module-local hidden global holding the generated callable closure for a
;; primitive referenced as a first-class value, plus an optional recursive
;; helper closure used by variadic wrapper bodies.
(define (scheme-prim-value-label path name)
  (append (module-path-list path) (list '%prim-value name)))
(define (scheme-prim-helper-label path name)
  (append (module-path-list path) (list '%prim-helper name)))

;; Per-module synthetic initializer function label (source-order globals).
(define (scheme-module-init-label path)
  (append (module-path-list path) (list '#%module-init)))

;; Hidden global label for a module-level side-effecting expression evaluated
;; during module initialization in source order.
(define (scheme-top-expr-label path index)
  (append (module-path-list path) (list '%top-expr index)))

;; Program-wide hidden symbol intern table (initialized by __scheme-start).
(define scheme-symbol-intern-table-label
  '(%scheme-runtime symbol-intern-table))
(define scheme-symbol-intern-table-capacity 256)
(define scheme-symbol-intern-table-size
  (+ 8 (* 8 scheme-symbol-intern-table-capacity)))

;; Compiler-generated scheme entry wrapper label; calls module initializers in
;; provider-first order then tailcalls the user entry function.
(define scheme-start-label '__scheme-start)

;; Scheme-owned raw cell holding the active per-call boundary-state pointer.
;; It is a raw Scheme data cell (not a GC value root) used only by the scheme
;; caller side to reload the boundary-state slot after an rt boundary call.
;; Boundary calls are non-reentrant within one scheme world; reentrant worlds
;; must extend this protocol explicitly instead of relying on an rt stack slot.
(define scheme-boundary-state-cell-label
  '(%scheme-runtime boundary-state-ptr))

;; v1 fixnum/immediate tags (design/scheme-core-ir.md §2.1)
(define (scheme-tag-fixnum n) (bitwise-ior (arithmetic-shift n 3) 1))
(define (scheme-tag-char cp) (bitwise-ior (arithmetic-shift cp 3) 2))
(define (scheme-tag-immediate i) (bitwise-ior (arithmetic-shift i 3) 3))
(define scheme-imm-false       (scheme-tag-immediate 0)) ; #x03
(define scheme-imm-true        (scheme-tag-immediate 1)) ; #x0b
(define scheme-imm-null        (scheme-tag-immediate 2)) ; #x13
(define scheme-imm-eof         (scheme-tag-immediate 3)) ; #x1b
(define scheme-imm-undefined   (scheme-tag-immediate 4)) ; #x23
(define scheme-imm-unspecified (scheme-tag-immediate 5)) ; #x2b

;; Parse-time primitive arity table.  It is the source of truth for surface
;; arity checks; lowering family predicates in lower/{prim,control,symbol,
;; object,number,hash}.rkt must stay in sync with the names listed here.
;;
;; name -> arity spec
;;   integer          exact arity
;;   (min max)        inclusive range; max #f means unbounded
;;   (min max even)   inclusive range with even arity required
(define scheme-primitives
  '(;; exact integer arithmetic / numeric predicates
    (+ . (0 #f)) (- . (1 #f)) (* . (0 #f))
    (quotient . 2) (remainder . 2) (modulo . 2)
    (= . (2 #f)) (< . (2 #f)) (> . (2 #f)) (<= . (2 #f)) (>= . (2 #f))
    (zero? . 1) (positive? . 1) (negative? . 1)
    (even? . 1) (odd? . 1) (abs . 1)
    (add1 . 1) (sub1 . 1) (min . (1 #f)) (max . (1 #f))
    (number? . 1) (integer? . 1) (exact-integer? . 1)
    (fixnum? . 1) (bignum? . 1) (exact? . 1)
    (fixnum-width . 0)
    ;; safe fixnum operations
    (fx+ . (0 #f)) (fx- . (1 #f)) (fx* . (0 #f))
    (fxquotient . 2) (fxremainder . 2) (fxmodulo . 2)
    (fxabs . 1)
    (fx= . (2 #f)) (fx< . (2 #f)) (fx> . (2 #f))
    (fx<= . (2 #f)) (fx>= . (2 #f))
    (fxmin . (1 #f)) (fxmax . (1 #f))
    (fxand . (0 #f)) (fxior . (0 #f)) (fxxor . (0 #f)) (fxnot . 1)
    (fxlshift . 2) (fxrshift . 2)
    ;; equality / control / box
    (eq? . 2) (eqv? . 2) (equal? . 2) (not . 1) (apply . (2 #f))
    (boolean? . 1) (char? . 1) (procedure? . 1)
    (void . (0 #f)) (void? . 1)
    (memq . 2) (memv . 2) (member . 2)
    (box . 1) (unbox . 1) (set-box! . 2) (box? . 1)
    ;; heap objects (runtime in runtime/scheme/objects.rt)
    (cons . 2) (car . 1) (cdr . 1) (pair? . 1) (null? . 1)
    (list? . 1) (length . 1) (list-ref . 2)
    (%append2 . 2)
    (make-vector . 2) (vector? . 1) (vector-length . 1)
    (vector-ref . 2) (vector-set! . 3) (list->vector . 1)
    (make-string . 2) (string? . 1) (string-length . 1)
    (string-ref . 2) (string=? . 2) (string-append . 2)
    (make-bytes . 2) (bytes? . 1) (bytes-length . 1)
    (bytes-ref . 2) (bytes-set! . 3)
    (symbol? . 1) (symbol->string . 1) (string->symbol . 1)
    ;; hash tables (runtime in runtime/scheme/hash.rt)
    (make-hash . (0 1)) (make-hasheq . (0 1)) (make-hasheqv . (0 1))
    (make-immutable-hash . (0 1)) (make-immutable-hasheq . (0 1))
    (make-immutable-hasheqv . (0 1))
    (hash . (0 #f even)) (hasheq . (0 #f even)) (hasheqv . (0 #f even))
    (hash? . 1) (hash-equal? . 1) (hash-eqv? . 1) (hash-eq? . 1)
    (mutable-hash? . 1) (immutable-hash? . 1)
    (hash-set! . 3) (hash-set . 3)
    (hash-ref . (2 3)) (hash-ref-key . (2 3))
    (hash-has-key? . 2) (hash-remove! . 2) (hash-clear! . 1)
    (hash-length . 1) (hash-empty? . 1)
    ;; control/continuation objects (v1 fixed/small-arity surface)
    (make-continuation-prompt-tag . 0)
    (default-continuation-prompt-tag . 0)
    (call-with-continuation-prompt . (1 3))
    (abort-current-continuation . (1 2))
    (call-with-composable-continuation . (1 2))
    (call-with-current-continuation . (1 2))
    (call/cc . (1 2))
    (call-with-escape-continuation . 1)
    (call/ec . 1)
    (continuation-prompt-available? . 1)
    (%with-continuation-mark . 3)
    (continuation-mark-set-first . 2)
    (dynamic-wind . 3)))

(define scheme-control-primitives
  '(make-continuation-prompt-tag
    default-continuation-prompt-tag
    call-with-continuation-prompt
    abort-current-continuation
    call-with-composable-continuation
    call-with-current-continuation
    call/cc
    call-with-escape-continuation
    call/ec
    continuation-prompt-available?
    %with-continuation-mark
    continuation-mark-set-first
    dynamic-wind))

(define (scheme-primitive? name)
  (and (assq name scheme-primitives) #t))

(define (scheme-primitive-arity-spec name)
  (define p (assq name scheme-primitives))
  (and p (cdr p)))

(define (scheme-primitive-arity name)
  (define p (assq name scheme-primitives))
  (cond
    [(not p) #f]
    [(exact-integer? (cdr p)) (cdr p)]
    [else #f]))

(define (scheme-primitive-arity-ok? name n)
  (define p (assq name scheme-primitives))
  (and p
       (let ([a (cdr p)])
         (cond
           [(exact-integer? a) (= n a)]
           [(list? a)
            (and (>= n (car a))
                 (or (not (cadr a)) (<= n (cadr a)))
                 (or (< (length a) 3)
                     (not (eq? (caddr a) 'even))
                     (even? n)))]
           [else #f]))))

(define (scheme-primitive-arity-label name)
  (define p (assq name scheme-primitives))
  (and p
       (let ([a (cdr p)])
         (cond
           [(exact-integer? a) (number->string a)]
           [(not (cadr a))
            (if (and (>= (length a) 3) (eq? (caddr a) 'even))
                (format "an even number >= ~a" (car a))
                (format "at least ~a" (car a)))]
           [(= (car a) (cadr a)) (number->string (car a))]
           [else (format "~a to ~a" (car a) (cadr a))]))))

(define (scheme-control-primitive? name)
  (and (memq name scheme-control-primitives) #t))

(define scheme-symbol-primitives
  '(string->symbol symbol? symbol->string))

(define (scheme-symbol-primitive? name)
  (and (memq name scheme-symbol-primitives) #t))

(define scheme-object-primitives
  '(cons car cdr pair? null? list? length list-ref %append2 memq memv member
    make-vector vector? vector-length vector-ref vector-set! list->vector
    make-string string? string-length string-ref string=? string-append
    make-bytes bytes? bytes-length bytes-ref bytes-set!
    box?))

(define (scheme-object-primitive? name)
  (and (memq name scheme-object-primitives) #t))
