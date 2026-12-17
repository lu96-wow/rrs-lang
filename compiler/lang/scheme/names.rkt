#lang racket/base

;; Scheme binding payloads and primitive table (pure printable data).

(provide add-scope-to-syntax
         make-scheme-fun-binding scheme-fun-binding?
         scheme-fun-binding-label
         make-scheme-global-binding scheme-global-binding?
         scheme-global-binding-label
         make-scheme-local-binding scheme-local-binding?
         scheme-local-binding-key
         scheme-primitive?
         scheme-primitive-arity
         scheme-control-primitive?
         scheme-fun-label-for
         scheme-module-key
         scheme-module-init-label
         scheme-start-label
         scheme-imm-false scheme-imm-true scheme-imm-null
         scheme-imm-eof scheme-imm-undefined scheme-imm-unspecified
         scheme-tag-fixnum scheme-tag-char scheme-tag-immediate)

(require "../../common/api.rkt")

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

(define (make-scheme-global-binding key label)
  (list 'scheme-global-binding key label))
(define (scheme-global-binding? x) (tagged-list? x 'scheme-global-binding))
(define (scheme-global-binding-label x) (list-ref x 2))

(define (make-scheme-local-binding key)
  (list 'scheme-local-binding key))
(define (scheme-local-binding? x) (tagged-list? x 'scheme-local-binding))
(define (scheme-local-binding-key x) (list-ref x 1))

(define (scheme-module-key path name)
  (list 'scheme-module-ref path name))

(define (scheme-fun-label-for path name)
  (append (module-path-list path) (list name)))

;; Per-module synthetic initializer function label (source-order globals).
(define (scheme-module-init-label path)
  (append (module-path-list path) (list '#%module-init)))

;; Compiler-generated scheme entry wrapper label; calls module initializers in
;; provider-first order then tailcalls the user entry function.
(define scheme-start-label '__scheme-start)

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

;; name -> fixed arity (v1 has no variadic primitives)
(define scheme-primitives
  '((+ . 2) (- . 2) (* . 2)
    (quotient . 2) (remainder . 2)
    (= . 2) (< . 2) (> . 2) (<= . 2) (>= . 2)
    (zero? . 1) (eq? . 2) (not . 1)
    (box . 1) (unbox . 1) (set-box! . 2)
    ;; control/continuation objects (v1 fixed arity)
    (make-continuation-prompt-tag . 0)
    (default-continuation-prompt-tag . 0)
    (call-with-continuation-prompt . 3)
    (continuation-prompt-available? . 1)
    (%with-continuation-mark . 3)
    (continuation-mark-set-first . 2)
    (dynamic-wind . 3)))

(define scheme-control-primitives
  '(make-continuation-prompt-tag
    default-continuation-prompt-tag
    call-with-continuation-prompt
    continuation-prompt-available?
    %with-continuation-mark
    continuation-mark-set-first
    dynamic-wind))

(define (scheme-primitive? name)
  (and (assq name scheme-primitives) #t))

(define (scheme-primitive-arity name)
  (let ([p (assq name scheme-primitives)]) (and p (cdr p))))

(define (scheme-control-primitive? name)
  (and (memq name scheme-control-primitives) #t))
