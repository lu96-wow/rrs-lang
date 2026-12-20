#lang racket/base

;; Scheme core IR metadata and deterministic metadata label helpers.
;;
;; The shared core IR carries opaque printable function metadata; this module
;; owns the scheme-specific shape and derived labels for code-desc, live-map,
;; frame-layout, case-desc, and dynamic app call sites.

(provide make-core-scheme-meta
         core-scheme-meta?
         core-scheme-meta-n-param
         core-scheme-meta-n-env
         core-scheme-meta-flags
         core-scheme-arity-info
         core-fun-scheme-meta
         core-fun-scheme?
         scheme-frame-layout-label
         scheme-code-desc-label
         scheme-live-map-label
         scheme-case-desc-label
         scheme-empty-case-desc-label
         scheme-app-args-label
         scheme-point-label
         scheme-stack-fault-label
         scheme-trap-label
         scheme-snapshot-fault-label)

(require racket/list
         "../../../rt/compiler/common/sexp.rkt"
         "../../../rt/compiler/core/ir.rkt")

;; (scheme (n-param n) (n-env m) (flags ...))
(define (core-scheme-meta? x) (tagged-list? x 'scheme))
(define (make-core-scheme-meta n-param [n-env 0] [flags '()])
  (list 'scheme
        (list 'n-param n-param)
        (list 'n-env n-env)
        (list 'flags flags)))
(define (core-scheme-meta-n-param m) (tagged-field m 'n-param))
(define (core-scheme-meta-n-env m)
  (let ([p (assq 'n-env (cdr m))]) (if p (cadr p) 0)))
(define (core-scheme-meta-flags m) (tagged-field m 'flags))

;; Effective call arity metadata for code-desc:
;;   (list arity-flags required-arity)
;; arity-flags: 0 = fixed, 1 = rest.
(define (core-scheme-arity-info meta)
  (define flags (and meta (core-scheme-meta-flags meta)))
  (define a (and (list? flags) (assq 'arity flags)))
  (if a
      (list (if (eq? (cadr a) 'rest) 1 0) (caddr a))
      (list 0 (core-scheme-meta-n-param meta))))

(define (core-fun-scheme-meta f)
  (define m (core-fun-meta f))
  (and (core-scheme-meta? m) m))
(define (core-fun-scheme? f)
  (and (core-fun? f) (core-fun-scheme-meta f) #t))

(define (label-chain x)
  (cond
    [(symbol? x) (list x)]
    [(string? x) (list x)]
    [(exact-integer? x) (list x)]
    [(pair? x) (append* (map label-chain x))]
    [else (list x)]))

(define (scheme-frame-layout-label fun-label)
  (append (label-chain fun-label) (list 'frame-layout)))
(define (scheme-code-desc-label fun-label)
  (append (label-chain fun-label) (list 'code-desc)))
(define (scheme-case-desc-label fun-label)
  (append (label-chain fun-label) (list 'case-desc)))
(define scheme-empty-case-desc-label 'scheme-empty-case-desc)

;; Scheme-world local runtime helper labels.  These belong to the scheme
;; artifact; they are deliberately prefixed and must not reuse rt's local
;; `stack-fault`/`underflow_entry` labels when worlds are linked together.
(define scheme-stack-fault-label 'scheme-stack-fault)
(define scheme-trap-label 'scheme-trap)
(define scheme-snapshot-fault-label 'scheme-snapshot-fault)
(define (scheme-app-args-label fun-label ret-label)
  (append (label-chain fun-label) (list 'app-args) (label-chain ret-label)))
(define (scheme-point-label fun-label point-label)
  (append (label-chain fun-label) (label-chain point-label)))
(define (scheme-live-map-label fun-label point-label)
  (append (label-chain fun-label) (list 'live-map)
          (label-chain point-label)))
