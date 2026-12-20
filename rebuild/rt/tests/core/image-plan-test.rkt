#lang racket/base

;; L3 image-plan tests: plan shape/validation, frozen init-desc/world-context
;; size checks, section ordering, anchor materialization, and composition.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/core/api.rkt")

(define raw-abi
  (make-code-abi 24 24 '() (make-code-ret 'raw 8)))
(define boot-abi
  (make-code-abi 24 24 '() (make-code-ret 'void)))

(define init-desc-items
  (append (list (asm-label 'init-desc))
          (for/list ([i (in-range 22)]) (list 'value 8 i))))

(define rt-artifact
  (make-world-artifact
   'rt
   (list
    (make-section 'boot 'code 4
                  (list (asm-label 'boot)
                        (asm-insn 'jalr 'x0 'x30 0)))
    (make-section 'rt-text 'code 4
                  (list (asm-label '(rt main))
                        (asm-insn 'jalr 'x0 'x30 0)))
    (make-section 'rt-data 'data 8
                  (list (asm-label '(rt g))
                        (list 'value 8 0)))
    (make-section 'boundary-rodata 'data 8 init-desc-items)
    (make-section 'world-context 'data 16
                  (list (asm-label 'world-context)
                        (list 'reserve 192)))
    (make-section 'arena 'data 16
                  (list (list 'align 16)
                        (list 'reserve 32))))
   (list
    (make-code-export 'boot boot-abi)
    (make-code-export '(rt main) raw-abi)
    (make-data-export 'init-desc 176 8)
    (make-data-export 'world-context 192 16)
    (make-anchor-export 'arena-start 'arena 'start))
   '()))

(define section-order
  '((rt boot)
    (rt rt-text)
    (rt rt-data)
    (rt boundary-rodata)
    (rt world-context)
    (rt arena)))

(define plan
  (make-image-plan
   '(rt)
   (make-image-ref 'rt 'boot)
   (make-image-ref 'rt '(rt main))
   (make-image-ref 'rt 'init-desc)
   (make-image-ref 'rt 'world-context)
   section-order))

(check-equal? (validate-image-plan plan) plan)
(check-equal? (validate-image-plan-against-artifacts plan (list rt-artifact)) plan)

(define image (compose-image (list rt-artifact) plan))
(check-true (image? image))
(define symbols (image-symbols image))
(for ([label (in-list '(boot init-desc world-context arena-start))])
  (check-not-false (assoc (list label) symbols)
                   (format "missing symbol ~a" label)))
(check-not-false (assoc '(rt main) symbols))
(check-equal? (image-entry image) (cadr (assoc '(boot) symbols)))

;; plan errors
(define (plan-fail p)
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-image-plan-against-artifacts p (list rt-artifact))
    #f))
(define (plan-shape-fail p)
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-image-plan p)
    #f))

(check-true (exn? (plan-shape-fail
                   (make-image-plan '(rt rt)
                                    (make-image-ref 'rt 'boot)
                                    (make-image-ref 'rt '(rt main))
                                    (make-image-ref 'rt 'init-desc)
                                    (make-image-ref 'rt 'world-context)
                                    section-order))))
(check-true (exn? (plan-shape-fail
                   (make-image-plan '()
                                    (make-image-ref 'rt 'boot)
                                    (make-image-ref 'rt '(rt main))
                                    (make-image-ref 'rt 'init-desc)
                                    (make-image-ref 'rt 'world-context)
                                    section-order))))

;; missing section in order
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt 'boot)
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         (list-tail section-order 1)))))

;; duplicate section in order
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt 'boot)
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         (append section-order (list '(rt boot)))))))

;; code after data
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt 'boot)
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         '((rt boot)
                           (rt rt-data)
                           (rt rt-text)
                           (rt boundary-rodata)
                           (rt world-context)
                           (rt arena))))))

;; boot ref not matching boot section's first label
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         section-order))))

;; missing export
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt 'missing-boot)
                         (make-image-ref 'rt '(rt main))
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         section-order))))

;; wrong export kind
(check-true
 (exn? (plan-fail
        (make-image-plan '(rt)
                         (make-image-ref 'rt 'boot)
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'init-desc)
                         (make-image-ref 'rt 'world-context)
                         section-order))))

;; wrong frozen init-desc size
(define bad-size-artifact
  (make-world-artifact
   'rt
   (list
    (make-section 'boot 'code 4
                  (list (asm-label 'boot)
                        (asm-insn 'jalr 'x0 'x30 0)))
    (make-section 'rt-text 'code 4
                  (list (asm-label '(rt main))
                        (asm-insn 'jalr 'x0 'x30 0)))
    (make-section 'boundary-rodata 'data 8
                  (list (asm-label 'init-desc)
                        (list 'value 8 0)))
    (make-section 'world-context 'data 16
                  (list (asm-label 'world-context)
                        (list 'reserve 192))))
   (list
    (make-code-export 'boot boot-abi)
    (make-code-export '(rt main) raw-abi)
    (make-data-export 'init-desc 8 8)
    (make-data-export 'world-context 192 16))
   '()))
(define small-plan
  (make-image-plan
   '(rt)
   (make-image-ref 'rt 'boot)
   (make-image-ref 'rt '(rt main))
   (make-image-ref 'rt 'init-desc)
   (make-image-ref 'rt 'world-context)
   '((rt boot) (rt rt-text) (rt boundary-rodata) (rt world-context))))
(define e
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-image-plan-against-artifacts small-plan (list bad-size-artifact))
    #f))
(check-true (exn? e))
(check-true (regexp-match? #rx"init-desc export size" (exn-message e)))

;; plan worlds must match artifacts exactly
(check-true
 (exn? (with-handlers ([exn:fail? (lambda (e) e)])
         (validate-image-plan-against-artifacts
          (make-image-plan '(rt other)
                           (make-image-ref 'rt 'boot)
                           (make-image-ref 'rt '(rt main))
                           (make-image-ref 'rt 'init-desc)
                           (make-image-ref 'rt 'world-context)
                           section-order)
          (list rt-artifact))
         #f)))

(printf "tests/core/image-plan: ok\n")
