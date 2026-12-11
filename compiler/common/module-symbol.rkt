#lang racket/base

;; 12 §3: label chains, type structs, and module symbols.
;;
;; This module is pure data: it does not depend on syntax objects or the
;; expander.  It is the identity layer used by scope tables, parse, static,
;; and (later) provide/require and the linker.

(provide
 (struct-out label-chain)
 (struct-out type)
 (struct-out module-symbol)
 make-label-chain
 label-chain->datum
 datum->label-chain
 type->datum
 datum->type
 builtin-type
 value-type
 s64-type
 macro-type
 make-module-symbol
 module-symbol-name
 module-symbol-path
 module-symbol->datum
 datum->module-symbol)

(require racket/list
         racket/match)

;; ---------------------------------------------------------------------------
;; label chains

(struct label-chain (labels id) #:transparent
  #:property prop:custom-write
  (lambda (lc port mode)
    (if (label-chain? lc)
        (fprintf port "#<label-chain:~s>" (label-chain-labels lc))
        (display lc port))))

(define label-chain-counter 0)
(define label-chain-table (make-hash))

;; Labels are symbols from root to leaf.  The id is interning-only and is not
;; serialized; reading a datum re-interns the chain.
(define (make-label-chain labels)
  (unless (and (list? labels) (andmap symbol? labels))
    (raise-argument-error 'make-label-chain "(listof symbol?)" labels))
  (hash-ref! label-chain-table
             labels
             (lambda ()
               (begin0 (label-chain labels label-chain-counter)
                       (set! label-chain-counter (add1 label-chain-counter))))))

(define (label-chain->datum lc)
  (unless (label-chain? lc)
    (raise-argument-error 'label-chain->datum "label-chain?" lc))
  (label-chain-labels lc))

(define (datum->label-chain d)
  (make-label-chain d))

;; ---------------------------------------------------------------------------
;; types

(struct type (labels kind size align gc info) #:transparent
  #:property prop:custom-write
  (lambda (t port mode)
    (if (type? t)
        (fprintf port "#<type:~s:~s>" (label-chain-labels (type-labels t)) (type-kind t))
        (display t port))))

(define (builtin-type name kind size align gc info)
  (type (make-label-chain (list 'builtin name)) kind size align gc info))

(define value-type
  (builtin-type 'value 'value 8 8 'value 'value))

(define s64-type
  (builtin-type 's64 'scalar 8 8 'raw (list 'bnum 64 #t)))

;; Macro types are label-less (12 §3.2) and carry only the phase in `info`.
(define macro-type
  (type (make-label-chain '()) 'macro #f #f #f '(macro 1)))

(define (type-info->datum info)
  (match info
    ;; field : (name type offset) in memory; the pure datum is
    ;; (name offset type-datum), matching 12 §3.2.
    [(list 'struct fields)
     (list 'struct
           (for/list ([f (in-list fields)])
             (match f
               [(list name t offset)
                (list name offset (type->datum t))]
               [_ (raise-argument-error 'type->datum "struct field datum" f)])))]
    [(list 'array elem n)
     (list 'array (type->datum elem) n)]
    [(list 'lambda-ptr params ret)
     (list 'lambda-ptr (for/list ([p (in-list params)]) (type->datum p))
           (type->datum ret))]
    [_ info]))

(define (type-info<-datum info)
  (match info
    [(list 'struct fields)
     (list 'struct
           (for/list ([f (in-list fields)])
             (match f
               [(list name offset t)
                (list name (datum->type t) offset)]
               [_ (raise-argument-error 'datum->type "struct field datum" f)])))]
    [(list 'array elem n)
     (list 'array (datum->type elem) n)]
    [(list 'lambda-ptr params ret)
     (list 'lambda-ptr (for/list ([p (in-list params)]) (datum->type p))
           (datum->type ret))]
    [_ info]))

(define (type->datum t)
  (unless (type? t)
    (raise-argument-error 'type->datum "type?" t))
  (list 'type
        (label-chain->datum (type-labels t))
        (type-kind t)
        (type-size t)
        (type-align t)
        (type-gc t)
        (type-info->datum (type-info t))))

(define (datum->type d)
  (match d
    [(list 'type labels kind size align gc info)
     (type (datum->label-chain labels) kind size align gc
           (type-info<-datum info))]
    [_ (raise-argument-error 'datum->type "type datum" d)]))

;; ---------------------------------------------------------------------------
;; module symbols

(struct module-symbol (labels space kind type) #:transparent
  #:property prop:custom-write
  (lambda (ms port mode)
    (if (module-symbol? ms)
        (fprintf port "#<module-symbol:~s:~s:~s>"
                 (label-chain-labels (module-symbol-labels ms))
                 (module-symbol-space ms)
                 (module-symbol-kind ms))
        (display ms port))))

(define (check-space/kind! who space kind)
  (case space
    [(value)
     (unless (memq kind '(variable procedure))
       (raise-argument-error who "(or/c 'variable 'procedure) for value space" kind))]
    [(type)
     (unless (eq? kind 'type)
       (raise-argument-error who "'type for type space" kind))]
    [(macro)
     (unless (eq? kind 'macro)
       (raise-argument-error who "'macro for macro space" kind))]
    [else
     (raise-argument-error who "(or/c 'value 'type 'macro)" space)]))

(define (make-module-symbol labels space kind type)
  (unless (label-chain? labels)
    (raise-argument-error 'make-module-symbol "label-chain?" labels))
  (unless (type? type)
    (raise-argument-error 'make-module-symbol "type?" type))
  (check-space/kind! 'make-module-symbol space kind)
  (module-symbol labels space kind type))

(define (module-symbol-path ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol-path "module-symbol?" ms))
  (drop-right (label-chain-labels (module-symbol-labels ms)) 1))

(define (module-symbol-name ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol-name "module-symbol?" ms))
  (define labels (label-chain-labels (module-symbol-labels ms)))
  (and (pair? labels) (last labels)))

(define (module-symbol->datum ms)
  (unless (module-symbol? ms)
    (raise-argument-error 'module-symbol->datum "module-symbol?" ms))
  (list 'module-symbol
        (label-chain->datum (module-symbol-labels ms))
        (module-symbol-space ms)
        (module-symbol-kind ms)
        (type->datum (module-symbol-type ms))))

(define (datum->module-symbol d)
  (match d
    [(list 'module-symbol labels space kind type-datum)
     (make-module-symbol (datum->label-chain labels)
                         space
                         kind
                         (datum->type type-datum))]
    [_ (raise-argument-error 'datum->module-symbol "module-symbol datum" d)]))
