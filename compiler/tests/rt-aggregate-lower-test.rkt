#lang racket/base
(require rackunit
         racket/list
         "../frontend/api.rkt"
         "../typecheck/api.rkt"
         "../liveness/api.rkt"
         "../regalloc/api.rkt"
         "../layout/api.rkt"
         "../lang/rt/api.rkt"
         "../lang/asm/api.rkt"
         "../common/api.rkt"
         "../types/api.rkt"
         "../driver/api.rkt"
         "../core/api.rkt"
         "../asm-region/api.rkt"
         "../backend/api.rkt")

;; Step 4 of 0034: aggregate values lower to frame slots; whole assignment,
;; field/index place copies, aggregate parameters and hidden-sret returns.

(define src
  "(module m rt
     (struct Point ((x s64) (y s64)))
     (struct Line ((a Point) (b Point)))

     (define-fun idp ((Point p)) Point (return p))
     (define-fun bump ((Point p)) Point
       (set! (field-ref p x) (+ (field-ref p x) 1))
       (return p))
     (define-fun tailp ((Point p)) Point
       (return (idp p)))

     (define-fun f () s64
       (define-var (Point p) (make Point (x 1) (y 2)))
       (define-var (Point q) (make-zero Point))
       (set! q p)
       (set! (field-ref q x) 3)
       (define-var ((ptr Point) pp) (get-addr q))
       (set! (field-ref (deref pp) y) 4)
       (set! (deref pp) (make Point (x 5) (y 6)))
       (define-var ((array s64 3) arr) (array-of s64 1 2 3))
       (set! (index-ref arr 0) 5)
       (define-var (Line l) (make Line (a p) (b q)))
       (set! (field-ref (field-ref l a) x) 9)
       (define-var (Point r) (bump p))
       (define-var (Point s) (tailp r))
       (return (+ (+ (field-ref (deref pp) x) (field-ref s x))
                  (index-ref arr 0))))
     (provide f))")

(define pa (analyze-program (expand-rt-program (read-syntax-string src))))
(define checked (hash-ref (program-analysis-checked pa) 'm))
(define bm (verify-module (lower-module checked)))

;; Both aggregate-returning functions have a hidden sret parameter appended
;; after their source formals.
(define (code-by-name name)
  (for/first ([c (in-list (bir-module-codes bm))]
              #:when (eq? (key-name (bir-code-sym c)) name))
    c))
(define idp (code-by-name 'idp))
(define bump (code-by-name 'bump))
(define tailp (code-by-name 'tailp))
(check-equal? (length (bir-code-params idp)) 2) ; Point + sret ptr
(check-equal? (length (bir-code-params bump)) 2)
(check-equal? (length (bir-code-params tailp)) 2)

;; BIR contains aggregate copies and zeroing.
(define all-instrs
  (append* (for/list ([c (in-list (bir-module-codes bm))])
             (bir-code-instrs c))))
(check-true (for/or ([i (in-list all-instrs)]) (i-copy-at? i)))
(check-true (for/or ([i (in-list all-instrs)]) (i-zero? i)))

;; Aggregates do not enter register allocation.
(define asm-prep
  (prepare-asm-regions bm
                       #:effects vasm-instr-effects
                       #:physical-register? vasm-physical-register?
                       #:normalize-preg normalize-physical-register))
(define allocated (allocate-registers bm asm-prep))
(define native (lower-asm-regions allocated asm-prep
                                  #:native vasm-instr->native
                                  #:spill-load asm-spill-load
                                  #:spill-store asm-spill-store
                                  #:normalize-preg normalize-physical-register))
(define mcs (machine-module-codes native))
(for-each bir-check! (map machine-code-code mcs))
(for ([mc (in-list mcs)])
  (define c (machine-code-code mc))
  (define regs (slot-allocation-regs (machine-code-slot-alloc mc)))
  (for ([s (in-list (frame-layout-slots (bir-code-layout c)))])
    (when (or (type-struct? (slot-type s)) (type-array? (slot-type s)))
      (check-false (hash-ref regs s #f)))))

(printf "rt-aggregate-lower-test: ok\n")
