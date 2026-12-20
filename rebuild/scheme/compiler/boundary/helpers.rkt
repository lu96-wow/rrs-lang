#lang racket/base

;; Scheme-owned runtime helper ABI manifest.
;;
;; Built-in Scheme primitives (objects/numbers/hash/symbol) lower to calls on
;; the Scheme runtime library.  Those helpers are compiled by the rt frontend
;; and therefore have raw L1 code ABI, but their Scheme-facing conversions,
;; state-param index and GC flags belong to the Scheme layer, exactly like
;; imported boundary entries.
;;
;; This table is the single source of truth for built-in runtime helper calls:
;; lowering looks entries up here instead of carrying a second ABI convention.
;; The public shape is the same printable `scheme-boundary-manifest` used by
;; L2 boundary projection, so the same structural validation and eventual
;; ABI-vs-L1-export diagnostics apply to both external imports and built-ins.
;;
;; Entry names use the historical `module.name/function` spelling in source
;; but normalize to link-label chains `(module.name function)` in the manifest.

(provide scheme-runtime-helper-manifest
         scheme-runtime-helper-entries
         runtime-helper-name->label
         runtime-helper-find
         validate-scheme-runtime-helper-manifest)

(require "manifest.rkt"
         "../../../rt/compiler/core/link-contract.rkt")

(define (runtime-helper-name->label entry-name)
  (cond
    [(list? entry-name) entry-name]
    [(symbol? entry-name)
     (define s (symbol->string entry-name))
     (define slash
       (for/fold ([idx #f]) ([i (in-naturals)] [ch (in-string s)])
         (if (char=? ch #\/) i idx)))
     (if slash
         (list (string->symbol (substring s 0 slash))
               (string->symbol (substring s (add1 slash))))
         (list entry-name))]
    [else
     (raise-arguments-error 'scheme-runtime-helpers
                            "bad runtime helper name"
                            "name" entry-name)]))

(define (helper name args ret [state-param #f] [flags '(leaf)])
  (make-boundary-entry (runtime-helper-name->label name)
                       args ret state-param flags))

;; ---------------------------------------------------------------------------
;; scheme.objects/* helpers (44 entries)

(define object-helper-entries
  (list
   ;; allocation: the only may-gc? built-in helper; explicit state-param slot
   ;; is the trailing rt parameter (index 1) and receives the per-process ctx
   ;; handle (rt reloads ctx.wc-boundary-state across GC).
   (helper 'scheme.objects/object-alloc '(raw) 'raw 1 '(may-gc?))

   ;; pairs / lists
   (helper 'scheme.objects/pair-init '(raw raw raw) 'void)
   (helper 'scheme.objects/pair-p '(raw) 'boolean)
   (helper 'scheme.objects/pair-car '(raw) 'raw)
   (helper 'scheme.objects/pair-cdr '(raw) 'raw)
   (helper 'scheme.objects/pair-set-cdr '(raw raw) 'void)
   (helper 'scheme.objects/list-p '(raw) 'boolean)
   (helper 'scheme.objects/list-length '(raw) 'fixnum)
   (helper 'scheme.objects/list-ref '(raw fixnum) 'raw)
   (helper 'scheme.objects/list-copy-to-vector '(raw raw fixnum) 'void)
   (helper 'scheme.objects/memq '(raw raw) 'raw)
   (helper 'scheme.objects/memv '(raw raw) 'raw)
   (helper 'scheme.objects/member '(raw raw) 'raw)

   ;; vectors
   (helper 'scheme.objects/vector-init '(raw fixnum raw) 'void)
   (helper 'scheme.objects/vector-p '(raw) 'boolean)
   (helper 'scheme.objects/vector-length '(raw) 'fixnum)
   (helper 'scheme.objects/vector-ref '(raw fixnum) 'raw)
   (helper 'scheme.objects/vector-set '(raw fixnum raw) 'void)

   ;; strings
   (helper 'scheme.objects/string-fill-init '(raw fixnum raw) 'void)
   (helper 'scheme.objects/string-append-init '(raw raw raw) 'void)
   (helper 'scheme.objects/string-const-init '(raw raw) 'void)
   (helper 'scheme.objects/string-const-set-word '(raw raw raw raw) 'void)
   (helper 'scheme.objects/string-p '(raw) 'boolean)
   (helper 'scheme.objects/string-byte-length '(raw) 'fixnum)
   (helper 'scheme.objects/string-length '(raw) 'fixnum)
   (helper 'scheme.objects/string-ref '(raw fixnum) 'raw)
   (helper 'scheme.objects/string-eq '(raw raw) 'boolean)

   ;; bytevectors
   (helper 'scheme.objects/bytes-init '(raw fixnum fixnum) 'void)
   (helper 'scheme.objects/bytes-const-init '(raw raw) 'void)
   (helper 'scheme.objects/bytes-const-set-word '(raw raw raw raw) 'void)
   (helper 'scheme.objects/bytes-p '(raw) 'boolean)
   (helper 'scheme.objects/bytes-length '(raw) 'fixnum)
   (helper 'scheme.objects/bytes-ref '(raw fixnum) 'fixnum)
   (helper 'scheme.objects/bytes-set '(raw fixnum fixnum) 'void)

   ;; symbols
   (helper 'scheme.objects/symbol-init '(raw raw) 'void)
   (helper 'scheme.objects/symbol-intern-find '(raw raw) 'raw)
   (helper 'scheme.objects/symbol-intern-commit '(raw raw raw raw) 'raw)
   (helper 'scheme.objects/symbol-p '(raw) 'boolean)
   (helper 'scheme.objects/symbol-to-string '(raw) 'raw)

   ;; records / box
   (helper 'scheme.objects/record-init '(raw raw fixnum) 'void)
   (helper 'scheme.objects/record-set '(raw fixnum raw) 'void)
   (helper 'scheme.objects/record-type-p '(raw raw) 'boolean)
   (helper 'scheme.objects/record-type-ref '(raw raw fixnum) 'raw)
   (helper 'scheme.objects/box-p '(raw) 'boolean)))

;; ---------------------------------------------------------------------------
;; scheme.numbers/* helpers (43 entries)

(define number-helper-entries
  (list
   (helper 'scheme.numbers/int-p '(raw) 'boolean)
   (helper 'scheme.numbers/fixnum-p '(raw) 'boolean)
   (helper 'scheme.numbers/bignum-p '(raw) 'boolean)
   (helper 'scheme.numbers/int-cmp '(raw raw raw) 'boolean)
   (helper 'scheme.numbers/int-even-p '(raw) 'boolean)
   (helper 'scheme.numbers/int-odd-p '(raw) 'boolean)
   (helper 'scheme.numbers/int-min-op '(raw raw) 'raw)
   (helper 'scheme.numbers/int-max-op '(raw raw) 'raw)

   ;; variable-size bignum construction / arithmetic: leaf size query, then
   ;; scheme-managed allocation, then leaf *-into writing the result object.
   (helper 'scheme.numbers/bignum-init '(raw raw raw) 'void)
   (helper 'scheme.numbers/bignum-set-limb '(raw raw raw) 'void)
   (helper 'scheme.numbers/int-add-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-add-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-sub-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-sub-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-mul-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-mul-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-quotient-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-quotient-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-remainder-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-remainder-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-modulo-size '(raw raw) 'fixnum)
   (helper 'scheme.numbers/int-modulo-into '(raw raw raw) 'raw)
   (helper 'scheme.numbers/int-neg-size '(raw) 'fixnum)
   (helper 'scheme.numbers/int-neg-into '(raw raw) 'raw)
   (helper 'scheme.numbers/int-abs-size '(raw) 'fixnum)
   (helper 'scheme.numbers/int-abs-into '(raw raw) 'raw)

   ;; safe fixnum operations
   (helper 'scheme.numbers/fx-add '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-sub '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-mul '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-neg '(raw) 'raw)
   (helper 'scheme.numbers/fx-abs '(raw) 'raw)
   (helper 'scheme.numbers/fx-quotient '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-remainder '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-modulo '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-cmp '(raw raw raw) 'boolean)
   (helper 'scheme.numbers/fx-min '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-max '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-and '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-ior '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-xor '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-not '(raw) 'raw)
   (helper 'scheme.numbers/fx-lshift '(raw raw) 'raw)
   (helper 'scheme.numbers/fx-rshift '(raw raw) 'raw)))

;; ---------------------------------------------------------------------------
;; scheme.hash/* helpers (29 entries)

(define hash-helper-entries
  (list
   (helper 'scheme.hash/hash-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-equal-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-eqv-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-eq-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-mutable-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-immutable-p '(raw) 'boolean)
   (helper 'scheme.hash/hash-init-handle '(raw raw raw) 'void)
   (helper 'scheme.hash/hash-install '(raw raw) 'void)
   (helper 'scheme.hash/hash-storage-init '(raw raw) 'void)
   (helper 'scheme.hash/hash-capacity '(raw) 'fixnum)
   (helper 'scheme.hash/hash-len '(raw) 'fixnum)
   (helper 'scheme.hash/hash-mode '(raw) 'fixnum)
   (helper 'scheme.hash/hash-needs-grow '(raw) 'boolean)
   (helper 'scheme.hash/hash-get-trap '(raw raw) 'raw)
   (helper 'scheme.hash/hash-get-default '(raw raw raw) 'raw)
   (helper 'scheme.hash/hash-get-key-trap '(raw raw) 'raw)
   (helper 'scheme.hash/hash-get-key-default '(raw raw raw) 'raw)
   (helper 'scheme.hash/hash-has-key '(raw raw) 'boolean)
   (helper 'scheme.hash/hash-put-raw '(raw raw raw raw) 'void)
   (helper 'scheme.hash/hash-put-mut '(raw raw raw) 'void)
   (helper 'scheme.hash/hash-remove '(raw raw) 'void)
   (helper 'scheme.hash/hash-clear '(raw) 'void)
   (helper 'scheme.hash/hash-copy-resize '(raw raw raw) 'void)
   (helper 'scheme.hash/hash-capacity-for '(raw) 'fixnum)
   (helper 'scheme.hash/hash-copy-to-handle '(raw raw raw raw) 'void)
   (helper 'scheme.hash/hash-assoc-capacity '(raw) 'fixnum)
   (helper 'scheme.hash/hash-populate-assocs '(raw raw) 'void)
   (helper 'scheme.hash/value-eqv '(raw raw) 'boolean)
   (helper 'scheme.hash/value-equal '(raw raw) 'boolean)))

(define runtime-helper-entries
  (append object-helper-entries number-helper-entries hash-helper-entries))

(define (scheme-runtime-helper-entries)
  runtime-helper-entries)

(define (scheme-runtime-helper-manifest)
  (make-scheme-boundary-manifest runtime-helper-entries))

(define (validate-scheme-runtime-helper-manifest)
  (define m (scheme-runtime-helper-manifest))
  (validate-scheme-boundary-manifest m)
  m)

;; ---------------------------------------------------------------------------
;; deterministic lookup

(define (entry-key symbol)
  (format "~s" (link-label->chain (runtime-helper-name->label symbol))))

(define helper-table
  (let ([h (make-hash)])
    (for ([e (in-list runtime-helper-entries)])
      (define k (entry-key (boundary-entry-symbol e)))
      (when (hash-has-key? h k)
        (raise-arguments-error 'scheme-runtime-helpers
                               "duplicate runtime helper entry"
                               "symbol" (boundary-entry-symbol e)))
      (hash-set! h k e))
    h))

(define (runtime-helper-find symbol)
  (hash-ref helper-table (entry-key symbol) #f))
