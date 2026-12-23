#lang racket/base

;; ABI single-source constants tests (design/rt-abi.md).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../abi/api.rkt")

;; ---------------------------------------------------------------------------
;; frame and segment layout

(check-equal? abi-frame-header-bytes 16)
(check-equal? abi-frame-alignment 16)
(check-equal? abi-frame-return-offset 0)
(check-equal? abi-frame-parent-offset 8)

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
(check-equal? (riscv64-fixed-role-register 'seg) 23)
(check-equal? (riscv64-fixed-role-register 'slim) 24)
(check-equal? (riscv64-fixed-role-register 'lim) 25)
(check-equal? (riscv64-fixed-role-register 'ap) 26)
(check-equal? (riscv64-fixed-role-register 'sfp) 27)
(check-equal? (riscv64-fixed-role-of-register 27) 'sfp)
(check-equal? (riscv64-fixed-role-of-register 28) #f)
(check-true (riscv64-fixed-role? 'sfp))
(check-false (riscv64-fixed-role? 'a0))

;; all remaining registers are scratch, including ra/sp
(check-true (and (andmap (lambda (r) (memq r riscv64-scratch-registers))
                         '(ra sp a1 a7 s0 s5 t6)) #t))
(check-true (and (andmap (lambda (r) (not (memq r riscv64-scratch-registers)))
                         '(zero rv seg slim lim ap sfp)) #t))

(check-equal? (length (riscv64-abi-summary)) 8)
(check-equal? (length (abi-layout-summary)) 4)

;; raw frame metadata descriptors
(check-equal? abi-slot-classes '(raw ptr value))
(check-true (abi-slot-class? 'raw))
(check-false (abi-slot-class? 'tagged))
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
(check-equal? abi-code-map-count-bytes 8)
(check-equal? abi-code-map-entry-bytes 16)
(check-equal? abi-code-map-entry-pc-offset 0)
(check-equal? abi-code-map-entry-mask-offset 8)
(check-equal? abi-code-map-mask-word-bytes 8)

(printf "tests/abi/abi: ok\n")
