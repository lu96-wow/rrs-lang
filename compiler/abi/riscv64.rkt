#lang racket/base

;; RV64 target ABI profile and physical register numbering.
;;
;; Single source of truth for register names, fixed raw-ABI roles, and the
;; allocatable/scratch register partition.  Backend passes and runtime emitters
;; must import this module instead of repeating register numbers.

(provide
 ;; machine constants
 riscv64-word-bytes
 riscv64-object-align
 riscv64-frame-align
 riscv64-segment-align
 ;; ISA baseline
 riscv64-isa-profile
 riscv64-optional-extensions
 ;; register table
 riscv64-register-numbers
 riscv64-register-number
 riscv64-register-name
 riscv64-abi-names
 riscv64-abi-name
 riscv64-abi-register
 riscv64-register-name?
 riscv64-canonical-register
 ;; fixed ABI roles
 riscv64-fixed-role-register-numbers
 riscv64-fixed-role-register
 riscv64-fixed-role-of-register
 riscv64-scratch-registers
 riscv64-fixed-role?
 ;; printable summary
 riscv64-abi-summary)

;; ---------------------------------------------------------------------------
;; machine constants

(define riscv64-word-bytes 8)
(define riscv64-object-align 8)
(define riscv64-frame-align 16)
(define riscv64-segment-align 16)

(define riscv64-isa-profile
  '(rv64i m a zicsr zifencei))

(define riscv64-optional-extensions
  '(b v zba zbb zbc zbs))

;; ---------------------------------------------------------------------------
;; register numbering (x0..x31)

(define riscv64-register-numbers
  '((zero . 0)   (ra . 1)    (sp . 2)    (gp . 3)    (tp . 4)
    (t0 . 5)     (t1 . 6)    (t2 . 7)    (s0 . 8)    (fp . 8)
    (s1 . 9)     (a0 . 10)   (a1 . 11)   (a2 . 12)   (a3 . 13)
    (a4 . 14)    (a5 . 15)   (a6 . 16)   (a7 . 17)   (s2 . 18)
    (s3 . 19)    (s4 . 20)   (s5 . 21)   (s6 . 22)   (s7 . 23)
    (s8 . 24)    (s9 . 25)   (s10 . 26)  (s11 . 27)  (t3 . 28)
    (t4 . 29)    (t5 . 30)   (t6 . 31)))

(define (x-register-name? sym)
  (and (symbol? sym)
       (let ([s (symbol->string sym)])
         (and (>= (string-length s) 2)
              (char=? (string-ref s 0) #\x)
              (let ([n (string->number (substring s 1) 10)])
                (and (exact-integer? n) (<= 0 n 31)))))))

(define (x-register-number sym)
  (string->number (substring (symbol->string sym) 1) 10))

(define (riscv64-register-number name)
  (cond
    [(and (exact-integer? name) (<= 0 name 31)) name]
    [(x-register-name? name) (x-register-number name)]
    [else
     (define hit (assq name riscv64-register-numbers))
     (unless hit
       (raise-argument-error 'riscv64-register-number "rv64 register name" name))
     (cdr hit)]))

(define (riscv64-register-name n)
  (unless (and (exact-integer? n) (<= 0 n 31))
    (raise-argument-error 'riscv64-register-name "register number 0..31" n))
  (riscv64-abi-name n))

;; Standard ABI aliases indexed by register number.
(define riscv64-abi-names
  '#(zero ra sp gp tp
     t0 t1 t2 s0 s1
     a0 a1 a2 a3 a4 a5 a6 a7
     s2 s3 s4 s5 s6 s7 s8 s9 s10 s11
     t3 t4 t5 t6))

(define (riscv64-abi-name n)
  (unless (and (exact-integer? n) (<= 0 n 31))
    (raise-argument-error 'riscv64-abi-name "register number 0..31" n))
  (vector-ref riscv64-abi-names n))

(define (riscv64-abi-register name)
  (riscv64-abi-name (riscv64-register-number name)))

(define (riscv64-register-name? x)
  (and (symbol? x)
       (with-handlers ([exn:fail? (lambda (_e) #f)])
         (riscv64-register-number x)
         #t)))

(define (riscv64-canonical-register name)
  (riscv64-abi-name (riscv64-register-number name)))

;; ---------------------------------------------------------------------------
;; fixed register roles for the raw rt ABI
;;
;; x0 is the hardwired zero; rv carries raw/scalar return values; seg/slim/lim
;; are the segmented-stack cursor/limit registers; sfp is the current raw
;; frame pointer; ap/ctx are reserved runtime roles.  Everything else is
;; caller-clobbered and available to the allocator except emitter scratch.

(define riscv64-fixed-role-register-numbers
  '((zero . 0)
    (rv . 10)
    (ctx . 22)
    (seg . 23)
    (slim . 24)
    (lim . 25)
    (ap . 26)
    (sfp . 27)))

(define (riscv64-fixed-role-register role)
  (define hit (assq role riscv64-fixed-role-register-numbers))
  (unless hit
    (raise-argument-error 'riscv64-fixed-role-register "fixed ABI role" role))
  (cdr hit))

(define (riscv64-fixed-role-of-register n)
  (for/first ([kv (in-list riscv64-fixed-role-register-numbers)]
              #:when (= (cdr kv) n))
    (car kv)))

(define (riscv64-fixed-role? role)
  (and (assq role riscv64-fixed-role-register-numbers) #t))

(define riscv64-scratch-registers
  (for/list ([n (in-range 0 32)]
             #:unless (riscv64-fixed-role-of-register n))
    (riscv64-abi-name n)))

;; ---------------------------------------------------------------------------
;; printable summary

(define (riscv64-abi-summary)
  (list
   (cons 'word-bytes riscv64-word-bytes)
   (cons 'object-align riscv64-object-align)
   (cons 'frame-align riscv64-frame-align)
   (cons 'segment-align riscv64-segment-align)
   (cons 'isa-profile riscv64-isa-profile)
   (cons 'optional-extensions riscv64-optional-extensions)
   (cons 'fixed-roles
         (for/list ([kv (in-list riscv64-fixed-role-register-numbers)])
           (list (car kv) (cdr kv) (riscv64-abi-name (cdr kv)))))
   (cons 'scratch-registers riscv64-scratch-registers)))
