#lang racket/base

;; Symbol lowering: canonical interning and the symbol primitive family.
;;
;; The runtime owns interning and symbol layout.  This pass emits leaf intern
;; lookup/commit sequences with scheme-managed allocation on the miss path and
;; lowers `string->symbol`, `symbol?`, and `symbol->string`.  Quoted constant
;; descriptor collection/materialization lives in `constant.rkt`.

(provide lower-symbol-value!
         symbol-primitive?
         lower-symbol-prim!)

(require racket/list
         "../../../rt/compiler/core/api.rkt"
         "../names.rkt"
         "../objects.rkt"
         "../errors.rkt"
         "state.rkt"
         "object.rkt")

;; ---------------------------------------------------------------------------
;; GC-safe interning and symbol constant materialization

;; Return the canonical interned symbol for a rooted name-string operand.
;; Lookup is leaf; only the miss path allocates.  Each allocated object gets a
;; complete header before the next possible GC safepoint.
(define (lower-intern-string! st name-op)
  (define name-op*
    (if (core-operand-slot? name-op)
        name-op
        (let ([slot (new-temp-slot! st 'intern-name)])
          (store-slot! st slot name-op)
          (core-s slot))))
  (define result-slot (new-temp-slot! st 'symbol-result))
  (define table1 (emit-global-load! st scheme-symbol-intern-table-label
                                    "intern-table"))
  (define found
    (rt-call! st 'scheme.objects/symbol-intern-find 'raw
              (list table1 name-op*) '(raw raw)))
  (define found-v (ensure-vreg! st found raw-type 'raw "intern-found"))
  (define nz (new-vreg! st raw-type 'raw "intern-found?"))
  (emit! st 'cmp #f 'ne (core-v nz) found-v (core-i 0))
  (define hit-label (fresh-block-label! st))
  (define miss-label (fresh-block-label! st))
  (define done-label (fresh-block-label! st))
  (emit-term! st 'brnz #f (core-v nz) hit-label miss-label)

  (start-block! st hit-label)
  (store-slot! st result-slot found-v)
  (emit-term! st 'jump #f done-label)

  (start-block! st miss-label)
  (define cand (alloc-object! st (core-i symbol-size)))
  ;; Give the candidate a complete symbol header before the next allocation.
  (rt-call! st 'scheme.objects/symbol-init 'void
            (list cand name-op*) '(raw raw))
  (define cell (alloc-object! st (core-i pair-size)))
  (define table2 (emit-global-load! st scheme-symbol-intern-table-label
                                    "intern-table"))
  (rt-call! st 'scheme.objects/symbol-intern-commit 'raw
            (list table2 name-op* cand cell)
            '(raw raw raw raw) result-slot)
  (emit-term! st 'jump #f done-label)

  (start-block! st done-label)
  (core-s result-slot))

(define (lower-symbol-value! st name)
  (define name-op (lower-string-constant! st name))
  (lower-intern-string! st name-op))

;; ---------------------------------------------------------------------------
;; symbol primitive family

(define (symbol-primitive? name)
  (and (memq name '(string->symbol symbol? symbol->string)) #t))

(define (lower-symbol-prim! st name arg-slots src)
  (define (need n)
    (unless (= n (length arg-slots))
      (scheme-fail 'scheme-lower
                   (format "~a expects ~a arguments" name n)
                   name src)))
  (case name
    [(string->symbol)
     (need 1)
     (lower-intern-string! st (core-s (car arg-slots)))]
    [(symbol?)
     (need 1)
     (rt-call! st 'scheme.objects/symbol-p 'boolean
               (list (core-s (car arg-slots))) '(raw))]
    [(symbol->string)
     (need 1)
     (rt-call! st 'scheme.objects/symbol-to-string 'raw
               (list (core-s (car arg-slots))) '(raw))]
    [else
     (scheme-fail 'scheme-lower
                  (format "internal: not a symbol primitive: ~a" name)
                  name src)]))
