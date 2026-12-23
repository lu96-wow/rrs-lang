#lang racket/base

;; ABI single-source constants tests (design/scheme-abi.md + design/rt-abi.md).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../abi/api.rkt")

(define (plist-get xs key)
  (cond
    [(null? xs) #f]
    [(eq? (car xs) key) (cadr xs)]
    [else (plist-get (cddr xs) key)]))

(define (all-builtin-codes-under-32)
  (andmap (lambda (c) (< c abi-builtin-type-max))
          (map cdr abi-type-codes)))

;; ---------------------------------------------------------------------------
;; tags and immediates

(check-equal? abi-tag-bits 3)
(check-equal? abi-tag-mask 7)
(check-equal? (list abi-tag-heap-pointer abi-tag-fixnum abi-tag-char
                    abi-tag-immediate abi-tag-foreign-pointer)
              '(0 1 2 3 4))
(check-equal? abi-reserved-tags '(5 6 7))

(check-equal? (map (lambda (kv) (bitwise-and (cdr kv) abi-tag-mask))
                   abi-immediates)
              '(3 3 3 3 3 3 3))
(check-equal? (map car abi-immediates)
              '(false true null eof undefined unspecified tombstone))
(check-equal? (map cdr abi-immediates)
              '(3 11 19 27 35 43 51))

;; fixnum range is 61-bit signed
(check-true (< abi-fixnum-least 0))
(check-equal? abi-fixnum-least (- (expt 2 60)))
(check-equal? abi-fixnum-greatest (- (expt 2 60) 1))

;; ---------------------------------------------------------------------------
;; object header

(check-equal? abi-object-header-bytes 8)
(check-equal? abi-object-payload-offset 8)

(define h (abi-make-object-header 24 (abi-type-code 'pair) 7 #b00010))
(check-equal? (bitwise-and h abi-object-header-tag-mask) 0)
(check-equal? (abi-object-header-size h) 24)
(check-equal? (abi-object-header-type h) (abi-type-code 'pair))
(check-equal? (abi-object-header-gc h) 7)
(check-equal? (abi-object-header-flags h) #b00010)

(check-exn exn:fail?
           (lambda () (abi-make-object-header 23 (abi-type-code 'pair))))
(check-exn exn:fail?
           (lambda () (abi-make-object-header 24 99999999)))

;; ---------------------------------------------------------------------------
;; type codes and descriptors

(define codes (map cdr abi-type-codes))
(check-true (andmap exact-integer? codes))
(check-equal? (length codes) (length (remove-duplicates codes)))
(check-equal? (map car abi-type-codes)
              '(pair utf-string utf-string-zero symbol vector bytevector
                closure box continuation prompt segment record
                winder mark bignum hash hash-storage case-closure flonum))
(check-equal? (abi-type-code 'pair) 1)
(check-equal? (abi-type-code 'segment) 11)
(check-equal? (abi-type-code 'record) 12)
(check-equal? (abi-type-name 1) 'pair)
(check-equal? (abi-type-name 12) 'record)
(check-true (all-builtin-codes-under-32))

(check-equal? (abi-type-descriptor-name (abi-type-descriptor 'pair)) 'pair)
(check-equal? (plist-get (cdr (abi-type-descriptor 'pair)) 'ptr-off) 0)
(check-equal? (plist-get (cdr (abi-type-descriptor 'pair)) 'n-ptr) 2)
(check-equal? (plist-get (cdr (abi-type-descriptor 'closure)) 'ptr-off) 1)
(check-equal? (plist-get (cdr (abi-type-descriptor 'utf-string)) 'n-ptr) 0)

;; ---------------------------------------------------------------------------
;; field offsets and sizes

(check-equal? abi-pair-size (+ abi-object-header-bytes 16))
(check-equal? abi-pair-car-offset 8)
(check-equal? abi-pair-cdr-offset 16)
(check-equal? abi-closure-header-size 16)
(check-equal? abi-closure-code-desc-offset 8)
(check-equal? abi-closure-free-offset 16)
(check-equal? abi-box-value-offset 8)
(check-equal? abi-string-length-offset 8)
(check-equal? abi-string-bytes-offset 12)
(check-equal? abi-string-zero-bytes-offset 8)
(check-equal? abi-symbol-name-offset 8)
(check-equal? abi-vector-data-offset 8)
(check-equal? abi-bytevector-data-offset 8)
(check-equal? abi-record-fields-offset 8)

(check-equal? abi-slot-classes '(raw ptr value))
(check-true (abi-slot-class? 'value))
(check-false (abi-slot-class? 'tagged))

;; ---------------------------------------------------------------------------
;; frame and segment layout

(check-equal? abi-frame-header-bytes 16)
(check-equal? abi-frame-return-offset 0)
(check-equal? abi-frame-parent-offset 8)
;; scheme ABI v2 frame header is separate from rt's raw 16B header
(check-equal? abi-scheme-frame-header-bytes 24)
(check-equal? abi-scheme-frame-return-offset 0)
(check-equal? abi-scheme-frame-parent-offset 8)
(check-equal? abi-scheme-frame-return-gc-info-offset 16)

(check-equal? abi-segment-header-bytes 64)
(check-equal? (map (lambda (x) (cdr x))
                   (list (cons 'link abi-segment-link-offset)
                         (cons 'owner abi-segment-owner-offset)
                         (cons 'limit abi-segment-limit-offset)
                         (cons 'used abi-segment-used-offset)
                         (cons 'flags abi-segment-flags-offset)
                         (cons 'ur-ret abi-segment-ur-ret-addr-offset)
                         (cons 'ur-parent abi-segment-ur-parent-sfp-offset)
                         (cons 'reserved abi-segment-reserved-offset)
                         (cons 'first-frame abi-segment-first-frame-offset)))
              '(0 8 16 24 32 40 48 56 64))
(check-equal? abi-segment-flag-frozen 1)
(check-equal? abi-segment-flag-bottom 2)

;; ---------------------------------------------------------------------------
;; RISC-V profile / registers

(check-equal? riscv64-word-bytes 8)
(check-equal? riscv64-frame-align 16)
(check-equal? riscv64-isa-profile '(rv64i m a f d c zicsr zifencei))
(check-true (and (memq 'b riscv64-optional-extensions)
                 (memq 'v riscv64-optional-extensions) #t))

(check-equal? (riscv64-register-number 'zero) 0)
(check-equal? (riscv64-register-number 'ra) 1)
(check-equal? (riscv64-register-number 'sp) 2)
(check-equal? (riscv64-register-number 'a0) 10)
(check-equal? (riscv64-register-number 'a7) 17)
(check-equal? (riscv64-register-number 'fp) 8)
(check-equal? (riscv64-register-number 's0) 8)
(check-equal? (riscv64-register-number 't6) 31)
(check-equal? (riscv64-abi-name 0) 'zero)
(check-equal? (riscv64-abi-name 27) 's11)
(check-equal? (riscv64-register-name 8) 's0)

(check-equal? (riscv64-fixed-role-register 'zero) 0)
(check-equal? (riscv64-fixed-role-register 'rv) 10)
(check-equal? (riscv64-fixed-role-register 'ctx) 22)
(check-equal? (riscv64-fixed-role-register 'seg) 23)
(check-equal? (riscv64-fixed-role-register 'slim) 24)
(check-equal? (riscv64-fixed-role-register 'lim) 25)
(check-equal? (riscv64-fixed-role-register 'ap) 26)
(check-equal? (riscv64-fixed-role-register 'sfp) 27)
(check-equal? (riscv64-fixed-role-of-register 27) 'sfp)
(check-equal? (riscv64-fixed-role-of-register 28) #f)
(check-true (riscv64-fixed-role? 'ctx))
(check-false (riscv64-fixed-role? 'a0))

;; all remaining registers are scratch, including ra/sp
(check-true (and (andmap (lambda (r) (memq r riscv64-scratch-registers))
                         '(ra sp a1 a7 s0 s5 t6)) #t))
(check-true (and (andmap (lambda (r) (not (memq r riscv64-scratch-registers)))
                         '(zero rv ctx seg slim lim ap sfp)) #t))

(check-equal? (length (riscv64-abi-summary)) 8)
(check-equal? (length (abi-layout-summary)) 9)

;; code metadata descriptors
(check-equal? abi-frame-alignment 16)
(check-equal? abi-code-desc-bytes 64)
(check-equal? abi-code-desc-entry-offset 0)
(check-equal? abi-code-desc-frame-size-offset 8)
(check-equal? abi-code-desc-nparam-offset 16)
(check-equal? abi-code-desc-param-slots-offset 24)
(check-equal? abi-code-desc-flags-offset 32)
(check-equal? abi-code-desc-flags-version-offset 32)
(check-equal? abi-code-desc-reserved-offset 40)
(check-equal? abi-code-desc-name-offset 48)
(check-equal? abi-code-desc-frame-layout-offset 56)
(check-equal? abi-frame-layout-bytes 112)
(check-equal? abi-frame-layout-size-offset 0)
(check-equal? abi-frame-layout-frame-size-offset 0)
(check-equal? abi-frame-layout-align-offset 8)
(check-equal? abi-frame-layout-slot-count-offset 16)
(check-equal? abi-frame-layout-nparam-offset 24)
(check-equal? abi-frame-layout-param-slots-offset 32)
(check-equal? abi-frame-layout-flags-offset 40)
(check-equal? abi-frame-layout-flags-version-offset 40)
(check-equal? abi-frame-layout-ptr-base-offset 48)
(check-equal? abi-frame-layout-ptr-count-offset 56)
(check-equal? abi-frame-layout-raw-base-offset 64)
(check-equal? abi-frame-layout-raw-count-offset 72)
(check-equal? abi-frame-layout-value-base-offset 80)
(check-equal? abi-frame-layout-value-count-offset 88)
(check-equal? abi-frame-layout-class-bitmap-ptr-offset 96)
(check-equal? abi-frame-layout-class-bitmap-offset 96)
(check-equal? abi-frame-layout-reserved-offset 104)
(check-equal? abi-gc-info-bytes 48)
(check-equal? abi-gc-info-flags-version-offset 0)
(check-equal? abi-gc-info-flags-offset 0)
(check-equal? abi-gc-info-live-mask-ptr-offset 8)
(check-equal? abi-gc-info-live-mask-offset 8)
(check-equal? abi-gc-info-frame-layout-ptr-offset 16)
(check-equal? abi-gc-info-frame-layout-offset 16)
(check-equal? abi-gc-info-aux-ptr-offset 24)
(check-equal? abi-gc-info-aux-offset 24)
(check-equal? abi-gc-info-resume-pc-offset 32)
(check-equal? abi-gc-info-reserved-offset 40)
(check-equal? abi-live-mask-word-bytes 8)
(check-equal? abi-scheme-metadata-version 2)
(check-equal? abi-gc-info-version 2)
(check-equal? (bitwise-and (abi-make-gc-info-flags-version abi-gc-info-site-kind-call-return)
                           #xffffffff)
              2)
(check-equal? (arithmetic-shift
               (bitwise-and (abi-make-gc-info-flags-version abi-gc-info-site-kind-alloc-slow-resume)
                            (arithmetic-shift #xff 32))
               -32)
              abi-gc-info-site-kind-alloc-slow-resume)
(check-equal? abi-type-desc-bytes 56)
(check-equal? abi-type-desc-type-offset 0)
(check-equal? abi-type-desc-kind-offset 8)
(check-equal? abi-type-desc-kind-flags-version-offset 8)
(check-equal? abi-type-desc-ptr-off-offset 16)
(check-equal? abi-type-desc-n-ptr-offset 24)
(check-equal? abi-type-desc-name-offset 32)
(check-equal? abi-type-desc-layout-ptr-offset 40)
(check-equal? abi-type-desc-layout-offset 40)
(check-equal? abi-type-desc-reserved-offset 48)
(check-equal? abi-object-layout-bytes 24)
(check-equal? abi-object-layout-flags-version-offset 0)
(check-equal? abi-object-layout-field-count-offset 8)
(check-equal? abi-object-layout-bitmap-ptr-offset 16)
(check-equal? (abi-type-desc-kind-code 'closure) 6)
(check-equal? abi-type-desc-nptr-dynamic -1)
(check-equal? abi-type-desc-nptr-nfree -2)
(check-equal? abi-code-map-entry-bytes 16)
(check-equal? abi-code-map-mask-word-bytes 8)
(check-equal? (abi-scheme-frame-slot-offset 0) 24)
(check-equal? (abi-scheme-frame-slot-offset 1) 32)
(check-equal? (abi-scheme-frame-size-for-slots 1) 32)
(check-equal? (abi-scheme-frame-size-for-slots 2) 48)
(check-equal? (abi-scheme-frame-size-for-slots 3) 48)

;; scheme GC context / code table / fatal exit codes
(check-equal? abi-scheme-context-bytes 128)
(check-equal? (map (lambda (x) (cdr x))
                   (list (cons 'from-start abi-ctx-from-start-offset)
                         (cons 'from-end abi-ctx-from-end-offset)
                         (cons 'to-start abi-ctx-to-start-offset)
                         (cons 'to-end abi-ctx-to-end-offset)
                         (cons 'globals-start abi-ctx-globals-start-offset)
                         (cons 'globals-end abi-ctx-globals-end-offset)
                         (cons 'constants-start abi-ctx-constants-start-offset)
                         (cons 'constants-end abi-ctx-constants-end-offset)
                         (cons 'extra-start abi-ctx-extra-roots-start-offset)
                         (cons 'extra-end abi-ctx-extra-roots-end-offset)
                         (cons 'symbol-table abi-ctx-symbol-table-offset)
                         (cons 'exception abi-ctx-current-exception-offset)
                         (cons 'parameters abi-ctx-current-parameters-offset)
                         (cons 'gc-count abi-ctx-gc-count-offset)
                         (cons 'type-desc-table abi-ctx-type-desc-table-offset)
                         (cons 'metadata-version abi-ctx-metadata-version-offset)))
              '(0 8 16 24 32 40 48 56 64 72 80 88 96 104 112 120))
(check-equal? abi-scheme-code-table-entry-bytes 32)
(check-equal? (map (lambda (x) (cdr x))
                   (list (cons 'start abi-scheme-code-table-start-offset)
                         (cons 'end abi-scheme-code-table-end-offset)
                         (cons 'desc abi-scheme-code-table-code-desc-offset)
                         (cons 'flags abi-scheme-code-table-flags-offset)))
              '(0 8 16 24))
(check-equal? (list abi-exit-type abi-exit-arity abi-exit-arithmetic-overflow
                    abi-exit-alloc-exhausted abi-exit-heap-corrupt
                    abi-exit-invalid-tag)
              '(12 13 14 16 17 18))

(printf "tests/abi/abi: ok\n")
