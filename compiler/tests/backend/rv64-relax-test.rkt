#lang racket/base

;; RV64 control-transfer relaxation tests: short/medium/long promotion,
;; monotone worklist propagation, ±2 GiB rejection, reserved scratch, align
;; fallback, and agreement with the external layout/check predicates.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../backend/rv64/relax.rkt"
         "../../backend/rv64/target.rkt"
         "../../backend/rt/regalloc.rkt"
         "../../abi/api.rkt"
         "../../../refs/racket-s-compiler/riscv/riscv-compiler/api.rkt")

(define target target-rv64-base)
(define scratch (rv64-relax-scratch-register))

(define (make-layout-spec [anchor 'entry])
  `((origin 0)
    (segments
     (segment (name c) (kind code) (start 0) (end #x100000000) (align 16)))
    (place c ,anchor)))

(define (relax-items items)
  (relax-code target (blockify items) '() (make-layout-spec) '()))

(define (all-code-items code)
  (append*
   (for/list ([b (in-list (code-blocks code))])
     (vector->list (list->vector (block-items b))))))

(define (find-first code pred)
  (for/first ([it (in-list (all-code-items code))] #:when (pred it)) it))

(define (check-with-external-layout! code [anchor 'entry])
  (define measured
    (layout-program target code '() (make-layout-spec anchor)))
  (define checked (check-layout target measured))
  (check-equal? (layout-problems checked) '()))

;; ---------------------------------------------------------------------------
;; staying short and B-type -> branch-jal

(define short-code
  (relax-items
   (list (list 'label 'entry)
         (list 'beq '(end) 'x5 'x6)
         (list 'label 'end)
         (list 'jal 'x0 '(entry)))))
(check-equal? (find-first short-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'beq))))
              '(beq (end) x5 x6))
(check-equal? (find-first short-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'jal))))
              '(jal x0 (entry)))

(define medium-code
  (relax-items
   (list (list 'label 'entry)
         (list 'beq '(end) 'x5 'x6)
         (list 'pad 5000)
         (list 'label 'end))))
(check-equal? (find-first medium-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'branch-jal))))
              '(branch-jal beq x5 x6 (end)))
(check-with-external-layout! medium-code)

;; Backward B-type branch outside range also promotes and grows the backward
;; offset correctly.
(define backward-medium-code
  (relax-items
   (list (list 'label 'loop)
         (list 'pad 5000)
         (list 'beq '(loop) 'x5 'x6))))
(check-equal? (find-first backward-medium-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'branch-jal))))
              '(branch-jal beq x5 x6 (loop)))
(check-with-external-layout! backward-medium-code 'loop)

;; ---------------------------------------------------------------------------
;; branch-jal -> branch-auipc-jalr (> ±1 MiB), scratch comes from target

(define far-cond-code
  (relax-items
   (list (list 'label 'entry)
         (list 'beq '(end) 'x5 'x6)
         (list 'pad 1100000)
         (list 'label 'end))))
(define far-cond
  (find-first far-cond-code
              (lambda (it) (and (pair? it) (eq? (car it) 'branch-auipc-jalr)))))
(check-true (and far-cond #t))
(check-equal? (cadr far-cond) scratch)
(check-equal? far-cond
              `(branch-auipc-jalr ,scratch beq x5 x6 (end)))
(check-false (memq (cadr far-cond) rv64-emitter-scratch-registers))
(check-with-external-layout! far-cond-code)

(define backward-far-cond-code
  (relax-items
   (list (list 'label 'loop)
         (list 'pad 1100000)
         (list 'beq '(loop) 'x5 'x6))))
(define backward-far-cond
  (find-first backward-far-cond-code
              (lambda (it) (and (pair? it) (eq? (car it) 'branch-auipc-jalr)))))
(check-equal? backward-far-cond
              `(branch-auipc-jalr ,scratch beq x5 x6 (loop)))
(check-with-external-layout! backward-far-cond-code 'loop)

;; ---------------------------------------------------------------------------
;; jal x0 -> jump-auipc-jalr (> ±1 MiB)

(define far-jump-code
  (relax-items
   (list (list 'label 'entry)
         (list 'jal 'zero '(end))
         (list 'pad 1100000)
         (list 'label 'end))))
(define far-jump
  (find-first far-jump-code
              (lambda (it) (and (pair? it) (eq? (car it) 'jump-auipc-jalr)))))
(check-equal? far-jump
              `(jump-auipc-jalr zero ,scratch (end)))
(check-false (memq (cadr far-jump) rv64-emitter-scratch-registers))
(check-false (memq (caddr far-jump) rv64-emitter-scratch-registers))
(check-with-external-layout! far-jump-code)

;; ---------------------------------------------------------------------------
;; monotone propagation: a binary expansion pushes a branch-jal over ±1 MiB

(define propagate-code
  (relax-items
   (list (list 'label 'entry)
         (list 'branch-jal 'beq 'x5 'x6 '(end)) ; A: initially just fits
         (list 'beq '(end) 'x7 'x8)              ; B: grows 4 -> 8 (+4)
         (list 'pad 1048564)
         (list 'label 'end))))
(check-equal? (find-first propagate-code
                          (lambda (it)
                            (and (pair? it)
                                 (eq? (car it) 'branch-auipc-jalr)
                                 (equal? (list-ref it 3) 'x5))))
              `(branch-auipc-jalr ,scratch beq x5 x6 (end)))
(check-equal? (find-first propagate-code
                          (lambda (it)
                            (and (pair? it)
                                 (eq? (car it) 'branch-jal)
                                 (equal? (cadr it) 'beq)
                                 (equal? (caddr it) 'x7))))
              '(branch-jal beq x7 x8 (end)))
(check-with-external-layout! propagate-code)

;; A label left inside block items is still a valid local target for the fast
;; path.
(define inner-label-code
  (relax-code target
              (make-code
               (list (make-block (list '(entry))
                                 (list (list 'beq '(mid) 'x5 'x6)
                                       (list 'pad 5000)
                                       (list 'label 'mid))))
               '())
              '()
              (make-layout-spec)
              '()))
(check-equal? (find-first inner-label-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'branch-jal))))
              '(branch-jal beq x5 x6 (mid)))

;; ---------------------------------------------------------------------------
;; non-local targets fall back to measured layout and use extern addresses

(define external-branch-code
  (relax-code target
              (blockify (list (list 'label 'entry)
                              (list 'beq '(far) 'x5 'x6)))
              '()
              (make-layout-spec)
              '((symbol (far) 2000000))))
(check-equal? (find-first external-branch-code
                          (lambda (it)
                            (and (pair? it) (eq? (car it) 'branch-auipc-jalr))))
              `(branch-auipc-jalr ,scratch beq x5 x6 (far)))

;; ---------------------------------------------------------------------------
;; beyond ±2 GiB is a hard error

(check-exn #rx"2 GiB"
           (lambda ()
             (relax-items
              (list (list 'label 'entry)
                    (list 'beq '(end) 'x5 'x6)
                    (list 'pad 2200000000)
                    (list 'label 'end)))))

(check-exn #rx"2 GiB"
           (lambda ()
             (relax-items
              (list (list 'label 'entry)
                    (list 'jal 'zero '(end))
                    (list 'pad 2200000000)
                    (list 'label 'end)))))

;; ---------------------------------------------------------------------------
;; align items use the measured-layout fallback and still converge

(define align-code
  (relax-items
   (list (list 'label 'entry)
         (list 'beq '(end) 'x5 'x6)
         (list 'align 16)
         (list 'pad 5000)
         (list 'label 'end))))
(check-equal? (find-first align-code
                          (lambda (it) (and (pair? it) (eq? (car it) 'branch-jal))))
              '(branch-jal beq x5 x6 (end)))
(check-with-external-layout! align-code)

;; ---------------------------------------------------------------------------
;; scratch is reserved by both allocators

(check-equal? (length (available-registers)) 18)
(for ([r (in-list (available-registers))])
  (check-false (memq r rv64-relax-scratch-registers))
  (check-false (memq r rv64-emitter-scratch-registers)))
(for ([r (in-list rv64-relax-scratch-registers)])
  (check-true (and (memq r riscv64-scratch-registers) #t))
  (check-false (memq r rv64-emitter-scratch-registers)))
(check-equal? scratch R-t5)

(printf "tests/backend/rv64-relax: ok\n")
