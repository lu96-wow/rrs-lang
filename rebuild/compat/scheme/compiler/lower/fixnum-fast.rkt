#lang racket/base

;; Compiler-emitted fixnum fast paths.
;;
;; The fast paths are ordinary core IR: low-tag guards, arithmetic-shift
;; untagging, scalar binop/cmp instructions, a 61-bit payload range check, and
;; retagging.  No language-specific backend op or inline asm is needed.  On a
;; guard failure control branches to a caller-supplied slow/trap label, so the
;; rt helpers in `scheme/runtime/numbers.rt` remain the canonical bignum and
;; error path.
;;
;; Result-slot contract: core IR has no phi nodes, so fast/slow branches join
;; through one caller-owned frame slot.  `emit-fixnum-*-fast!` writes that slot
;; on every success path and the caller's slow path must write the same slot
;; (not a fresh helper temporary) before jumping to `done-label`.
;;
;; Block-shape contract: operand tag checks are combined into one branch and
;; result-range checks branch directly to the caller's `done-label` / `fail-label`
;; after writing the join slot.  Keeping the fast path to one new block per
;; binary/unary op avoids bloating large functions' CFG and frame budget.

(provide emit-fixnum-tag-branch!
         emit-fixnum-tag-continue!
         emit-fixnum-binary-tag-branch!
         emit-fixnum-untag!
         emit-fixnum-binary-fast!
         emit-fixnum-unary-fast!
         fixnum-raw-binop
         fixnum-raw-cmp)

(require "../../../rt/compiler/core/api.rkt"
         "../objects.rkt"
         "state.rkt")

;; raw fixnum payload bounds: [-2^60, 2^60 - 1].
(define fixnum-payload-max (- (expt 2 60) 1))

(define (raw-vreg st type name)
  (new-vreg! st type 'raw name))

(define (fixnum-raw-binop st op a b name)
  (define id (raw-vreg st raw-type name))
  (emit! st 'binop #f op (core-v id) a b)
  (core-v id))

(define (fixnum-raw-cmp st cc a b name)
  (define id (raw-vreg st raw-type name))
  (emit! st 'cmp #f cc (core-v id) a b)
  (core-v id))

(define (fixnum-tag-ok st v name)
  (define low (fixnum-raw-binop st 'and v (core-i scheme-tag-mask)
                                (string->symbol (format "~a-tag" name))))
  (fixnum-raw-cmp st 'eq low (core-i scheme-fixnum-tag)
                  (string->symbol (format "~a-ok" name))))

(define (emit-fixnum-tag-branch! st op ok-label fail-label name)
  ;; Emit a branch terminator in the current block.  `op` may be a value slot,
  ;; vreg, or immediate.  The checked value is loaded before the branch.
  (define v (ensure-vreg! st op val-type 'value
                          (string->symbol (format "~a-val" name))))
  (define ok (fixnum-tag-ok st v name))
  (emit-term! st 'brnz #f ok ok-label fail-label)
  v)

(define (emit-fixnum-tag-continue! st op fail-label name)
  ;; Guard in the current block, then start a fresh success block and return
  ;; the loaded scheme value vreg (still live in the success block).
  (define ok-label (fresh-block-label! st))
  (define v (emit-fixnum-tag-branch! st op ok-label fail-label name))
  (start-block! st ok-label)
  v)

(define (emit-fixnum-binary-tag-branch! st a-op b-op ok-label fail-label name)
  ;; Check both operands in the current block with one combined branch, then
  ;; start `ok-label`.  Returns the loaded value vregs for the success block.
  (define a-v (ensure-vreg! st a-op val-type 'value
                            (string->symbol (format "~a-a-val" name))))
  (define b-v (ensure-vreg! st b-op val-type 'value
                            (string->symbol (format "~a-b-val" name))))
  (define a-ok (fixnum-tag-ok st a-v (string->symbol (format "~a-a" name))))
  (define b-ok (fixnum-tag-ok st b-v (string->symbol (format "~a-b" name))))
  (define both-ok (fixnum-raw-binop st 'and a-ok b-ok
                                    (string->symbol (format "~a-tags-ok" name))))
  (emit-term! st 'brnz #f both-ok ok-label fail-label)
  (start-block! st ok-label)
  (values a-v b-v))

(define (emit-fixnum-untag! st v name)
  (fixnum-raw-binop st 'sar v (core-i scheme-tag-bits)
                    (string->symbol (format "~a-raw" name))))

(define (raw-abs! st x name)
  ;; Branchless abs for a 61-bit signed raw payload: (x ^ (x >> 63)) - (x >> 63).
  (define mask (fixnum-raw-binop st 'sar x (core-i 63)
                                 (string->symbol (format "~a-sign" name))))
  (define xored (fixnum-raw-binop st 'xor x mask
                                  (string->symbol (format "~a-abs-xor" name))))
  (fixnum-raw-binop st 'sub xored mask
                    (string->symbol (format "~a-abs" name))))

(define (fixnum-fits-condition st raw name)
  ;; A 61-bit signed payload survives <<3 then arithmetic >>3 unchanged.
  (define shifted (fixnum-raw-binop st 'shl raw (core-i scheme-tag-bits)
                                    (string->symbol (format "~a-fits-shl" name))))
  (define back (fixnum-raw-binop st 'sar shifted (core-i scheme-tag-bits)
                                 (string->symbol (format "~a-fits-sar" name))))
  (fixnum-raw-cmp st 'eq back raw
                  (string->symbol (format "~a-fits" name))))

(define (store-tagged-result! st result-slot raw-op)
  (store-slot! st result-slot (tag-fixnum! st raw-op)))

(define (emit-fixnum-binary-fast! st name a-op b-op fail-label
                                  result-slot done-label)
  ;; Emits the fast path for `name` in '(add sub mul and or xor).  Success
  ;; stores a tagged fixnum in `result-slot` and jumps/branches to `done-label`;
  ;; failure branches to `fail-label`.  The current block is left terminated,
  ;; so the caller emits its slow/trap block before starting `done-label`.
  (define-values (a-v b-v)
    (let ([ok-label (fresh-block-label! st)])
      (emit-fixnum-binary-tag-branch! st a-op b-op ok-label fail-label name)))
  (case name
    [(and or xor)
     ;; Tagged bitwise operations can keep the low tag inline: AND/OR preserve
     ;; the 001 tag; XOR clears it, so restore bit 0 with OR 1.
     (define raw (fixnum-raw-binop st name a-v b-v
                                   (string->symbol (format "~a-fast" name))))
     (define tagged (if (eq? name 'xor)
                        (fixnum-raw-binop st 'or raw (core-i scheme-fixnum-tag)
                                          "xor-tag")
                        raw))
     (store-slot! st result-slot tagged)
     (emit-term! st 'jump #f done-label)]
    [(add sub)
     (define ra (emit-fixnum-untag! st a-v name))
     (define rb (emit-fixnum-untag! st b-v name))
     (define raw (fixnum-raw-binop st name ra rb
                                   (string->symbol (format "~a-fast" name))))
     (define fits (fixnum-fits-condition st raw name))
     (store-tagged-result! st result-slot raw)
     (emit-term! st 'brnz #f fits done-label fail-label)]
    [(mul)
     (define ra (emit-fixnum-untag! st a-v name))
     (define rb (emit-fixnum-untag! st b-v name))
     (define za (fixnum-raw-cmp st 'eq ra (core-i 0) "mul-za"))
     (define zb (fixnum-raw-cmp st 'eq rb (core-i 0) "mul-zb"))
     (define any-zero (fixnum-raw-binop st 'or za zb "mul-zero"))
     (define nonzero-label (fresh-block-label! st))
     ;; A zero product is always a fixnum; write the join slot before branching
     ;; so only the nonzero path needs an extra block.
     (store-slot! st result-slot (core-i scheme-fixnum-zero))
     (emit-term! st 'brnz #f any-zero done-label nonzero-label)
     (start-block! st nonzero-label)
     ;; |a| <= (positive-limit or negative-limit) / |b| avoids relying on a
     ;; wrapped 64-bit product for overflow detection.
     (define aa (raw-abs! st ra "mul-a"))
     (define bb (raw-abs! st rb "mul-b"))
     (define signs-xor (fixnum-raw-binop st 'xor ra rb "mul-signs"))
     (define neg-bit (fixnum-raw-binop st 'shr signs-xor (core-i 63)
                                      "mul-neg-bit"))
     (define limit (fixnum-raw-binop st 'add (core-i fixnum-payload-max) neg-bit
                                     "mul-limit"))
     (define bound (fixnum-raw-binop st 'div limit bb "mul-bound"))
     (define fits (fixnum-raw-cmp st 'le aa bound "mul-fits"))
     (define raw (fixnum-raw-binop st 'mul ra rb "mul-fast"))
     (store-tagged-result! st result-slot raw)
     (emit-term! st 'brnz #f fits done-label fail-label)]
    [else
     (error 'emit-fixnum-binary-fast! "unsupported fixnum op ~a" name)]))

(define (emit-fixnum-unary-fast! st name a-op fail-label
                                 result-slot done-label)
  ;; Emits the fast path for `name` in '(neg abs not).  Same calling contract as
  ;; `emit-fixnum-binary-fast!`.
  (define a-v (emit-fixnum-tag-continue! st a-op fail-label
                                         (string->symbol (format "~a-a" name))))
  (define ra (emit-fixnum-untag! st a-v name))
  (case name
    [(neg)
     (define raw (fixnum-raw-binop st 'sub (core-i 0) ra "neg-fast"))
     (define fits (fixnum-fits-condition st raw name))
     (store-tagged-result! st result-slot raw)
     (emit-term! st 'brnz #f fits done-label fail-label)]
    [(abs)
     (define raw (raw-abs! st ra "abs"))
     (define fits (fixnum-fits-condition st raw name))
     (store-tagged-result! st result-slot raw)
     (emit-term! st 'brnz #f fits done-label fail-label)]
    [(not)
     (define raw (fixnum-raw-binop st 'xor ra (core-i -1) "not-fast"))
     ;; Two's-complement NOT maps the 61-bit signed range onto itself.
     (store-tagged-result! st result-slot raw)
     (emit-term! st 'jump #f done-label)]
    [else
     (error 'emit-fixnum-unary-fast! "unsupported fixnum op ~a" name)]))
