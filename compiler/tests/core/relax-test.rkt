#lang racket/base

;; Branch/jump relaxation over printable asm s-exp.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../core/api.rkt"
         "../../core/riscv-api.rkt")

(define (site-field row key) (cadr (assq key (cdr row))))
(define (info-row info) (car (relax-info-sites info)))

(define (has-insn? items mnemonic)
  (and (ormap (lambda (it)
                (and (asm-insn? it)
                     (eq? (asm-insn-mnemonic it) mnemonic)))
              items)
       #t))

(define (find-insn/op items mnemonic)
  (findf (lambda (it)
           (and (asm-insn? it)
                (eq? (asm-insn-mnemonic it) mnemonic)))
         items))

;; ---------------------------------------------------------------------------
;; short forms stay short when in range

(define short-items
  (list (asm-label 'main)
        (asm-insn 'beq 'x10 'x0 (asm-sym 'near))
        (asm-label 'near)
        (asm-insn 'j (asm-sym 'done))
        (asm-label 'done)
        (asm-insn 'jalr 'x0 'x30 0)))

(define-values (short-out short-info) (relax-code short-items))
(check-equal? short-out short-items)
(check-equal? (relax-info-iterations short-info) 1)
(check-equal? (map (lambda (r) (site-field r 'form)) (relax-info-sites short-info))
              '(short short))

;; ---------------------------------------------------------------------------
;; branch beyond ±4KiB -> branch-jal

(define small-gap
  (for/list ([i (in-range 1200)])
    (asm-insn 'li 'x31 0)))

(define branch-jal-in
  (append
   (list (asm-label 'main)
         (asm-insn 'beq 'x10 'x0 (asm-sym 'far))
         (asm-label 'body))
   small-gap
   (list (asm-label 'far)
         (asm-insn 'jalr 'x0 'x30 0))))

(define-values (branch-jal-out branch-jal-info)
  (relax-code branch-jal-in))
(check-equal? (relax-info-iterations branch-jal-info) 2)
(define jal-site (info-row branch-jal-info))
(check-equal? (site-field jal-site 'form) 'branch-jal)
(check-equal? (site-field jal-site 'size) 8)
(check-true (> (site-field jal-site 'distance) 4094))
(check-true (< (site-field jal-site 'distance) 1048576))
(check-false (has-insn? branch-jal-out 'beq))
(define long-branch (find-insn/op branch-jal-out 'branch-jal))
(check-not-false long-branch)
(check-equal? long-branch
              (asm-insn 'branch-jal 'beq 'x10 'x0 (asm-sym 'far)))
(check-equal? (asm-insn->upstream long-branch)
              '(branch-jal beq x10 x0 (far)))
(check-equal? (asm-item-size long-branch) 8)

;; The relaxed form is accepted by the upstream layout/check/encode flow.
(define branch-jal-image (make-image branch-jal-out '()))
(check-true (image? branch-jal-image))
(define symbols (image-symbols branch-jal-image))
(check-not-false (assoc '(main) symbols))
(check-not-false (assoc '(far) symbols))

;; ---------------------------------------------------------------------------
;; a >1MiB gap exercises the far jump and far branch forms

(define big-li '(li x31 #x123456789abcdef))
(check-equal? (riscv-instruction-size big-li) 32)
(define big-gap
  (for/list ([i (in-range 33000)])
    (asm-raw big-li #f)))

(define long-jump-in
  (append
   (list (asm-label 'main)
         (asm-insn 'j (asm-sym 'far))
         (asm-label 'body))
   big-gap
   (list (asm-label 'far)
         (asm-insn 'jalr 'x0 'x30 0))))

(define-values (long-jump-out long-jump-info)
  (relax-code long-jump-in))
(check-equal? (relax-info-iterations long-jump-info) 2)
(define jump-site (info-row long-jump-info))
(check-equal? (site-field jump-site 'form) 'jump-auipc-jalr)
(check-equal? (site-field jump-site 'size) 8)
(check-true (> (site-field jump-site 'distance) 1048574))
(check-false (has-insn? long-jump-out 'j))
(define long-jump (find-insn/op long-jump-out 'jump-auipc-jalr))
(check-not-false long-jump)
(check-equal? long-jump
              (asm-insn 'jump-auipc-jalr 'x0 relax-scratch (asm-sym 'far)))
(check-equal? (asm-insn->upstream long-jump)
              (list 'jump-auipc-jalr 'x0 relax-scratch '(far)))
(check-equal? (asm-item-size long-jump) 8)

(define far-branch-in
  (append
   (list (asm-label 'main)
         (asm-insn 'beq 'x10 'x0 (asm-sym 'far))
         (asm-label 'body))
   big-gap
   (list (asm-label 'far)
         (asm-insn 'jalr 'x0 'x30 0))))

(define-values (far-branch-out far-branch-info)
  (relax-code far-branch-in))
(check-equal? (relax-info-iterations far-branch-info) 2)
(define far-site (info-row far-branch-info))
(check-equal? (site-field far-site 'form) 'branch-auipc-jalr)
(check-equal? (site-field far-site 'size) 12)
(check-true (> (site-field far-site 'distance) 1048576))
(check-false (has-insn? far-branch-out 'beq))
(define far-branch (find-insn/op far-branch-out 'branch-auipc-jalr))
(check-not-false far-branch)
(check-equal? far-branch
              (asm-insn 'branch-auipc-jalr
                        relax-scratch 'beq 'x10 'x0 (asm-sym 'far)))
(check-equal? (asm-insn->upstream far-branch)
              (list 'branch-auipc-jalr relax-scratch 'beq 'x10 'x0 '(far)))
(check-equal? (asm-item-size far-branch) 12)

;; The relaxation scratch is a reserved emitter scratch, never an allocated
;; value register.
(check-true (and (memq relax-scratch emitter-scratch-registers) #t))
(check-false (and (memq relax-scratch allocation-registers) #t))

;; Unknown target labels are left untouched so the upstream checker can report
;; them; relaxation itself must not crash.
(define unknown-target-items
  (list (asm-insn 'j (asm-sym 'missing))))
(define-values (unknown-target-out unknown-target-info)
  (relax-code unknown-target-items))
(check-equal? unknown-target-out unknown-target-items)
(check-equal? (site-field (info-row unknown-target-info) 'distance) #f)

(printf "tests/core/relax: ok\n")
