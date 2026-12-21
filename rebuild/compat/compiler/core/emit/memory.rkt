#lang racket/base

;; Emitter helpers for memory access, addresses, and operand values.

(provide errorf
         fits12?
         preg!
         qualify
         slot-off!
         slot-type!
         load-mnemonic
         store-mnemonic
         address-scratch-not-in
         address+
         emit-load*
         emit-store*
         emit-lea
         value->reg
         operand->reg
         emit-copy-bytes
         emit-zero-bytes)

(require racket/list
         "../ir.rkt"
         "../asm.rkt"
         "../frame.rkt"
         "../registers.rkt"
         "../types.rkt")

(define (errorf who fmt . args)
  (apply error who fmt args))

(define (fits12? n) (and (exact-integer? n) (<= -2048 n 2047)))

(define (preg! x who)
  (cond
    [(core-operand-preg? x) (core-operand-preg-name x)]
    [else (errorf who "expected preg, got ~a" x)]))

(define (qualify fun label)
  (list (core-fun-label fun) label))

(define (slot-off! layout id)
  (or (frame-layout-slot-offset layout id)
      (errorf 'emit "slot ~a has no frame offset" id)))

(define (slot-type! fun id)
  (define s (core-fun-slot-by-id fun id))
  (unless s (errorf 'emit "unknown slot ~a" id))
  (core-slot-type s))

(define (load-mnemonic t)
  (cond
    [(eq? t 'bool) 'lbu]
    [(type-bnum? t)
     (case (cadr t)
       [(8) (if (caddr t) 'lb 'lbu)]
       [(16) (if (caddr t) 'lh 'lhu)]
       [(32) (if (caddr t) 'lw 'lwu)]
       [(64) 'ld]
       [else (errorf 'emit "bad bnum width in ~s" t)])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (memq t '(addr val))) 'ld]
    [else (errorf 'emit "cannot load type ~s by value" t)]))

(define (store-mnemonic t)
  (cond
    [(eq? t 'bool) 'sb]
    [(type-bnum? t)
     (case (cadr t)
       [(8) 'sb] [(16) 'sh] [(32) 'sw] [(64) 'sd]
       [else (errorf 'emit "bad bnum width in ~s" t)])]
    [(or (type-ptr? t) (type-lambda-ptr? t) (memq t '(addr val))) 'sd]
    [else (errorf 'emit "cannot store type ~s by value" t)]))

;; ---------------------------------------------------------------------------
;; addresses and memory

;; Pick an emitter scratch that does not clobber a value or base register that
;; must survive the large-offset address calculation.
(define (address-scratch-not-in avoid)
  (or (findf (lambda (r) (not (memq r avoid))) '(x31 x30 x29))
      (errorf 'emit "no address scratch register available")))

(define (address+ dst base off)
  (cond
    [(zero? off) (list (asm-insn 'addi dst base 0))]
    [(fits12? off) (list (asm-insn 'addi dst base off))]
    [(not (eq? dst base))
     (list (asm-insn 'li dst off)
           (asm-insn 'add dst base dst))]
    [else
     (define tmp (address-scratch-not-in (list dst base)))
     (list (asm-insn 'li tmp off)
           (asm-insn 'add dst base tmp))]))

;; ---------------------------------------------------------------------------
;; The real memory emitters receive the layout explicitly.

(define (emit-mem-access layout who mnemonic reg base off)
  (cond
    [(core-operand-slot? base)
     (define so (slot-off! layout (core-operand-slot-id base)))
     (unless (core-operand-imm? off)
       (errorf who "~a offset must be immediate: ~a" who off))
     (define total (+ so (core-operand-imm-value off)))
     (if (fits12? total)
         (list (asm-insn mnemonic reg abi-sfp total))
         (let ([sc (address-scratch-not-in (list reg))])
           (append (address+ sc abi-sfp total)
                   (list (asm-insn mnemonic reg sc 0)))))]
    [(core-operand-preg? base)
     (define b (core-operand-preg-name base))
     (unless (core-operand-imm? off)
       (errorf who "~a offset must be immediate: ~a" who off))
     (define n (core-operand-imm-value off))
     (cond
       [(zero? n) (list (asm-insn mnemonic reg b 0))]
       [(fits12? n) (list (asm-insn mnemonic reg b n))]
       [else
        (define sc (address-scratch-not-in (list reg b)))
        (append (address+ sc b n)
                (list (asm-insn mnemonic reg sc 0)))])]
    [else (errorf who "bad ~a base: ~a" who base)]))

(define (emit-load* layout t dst base off)
  (define d (preg! dst 'load))
  (define insns (emit-mem-access layout 'load (load-mnemonic t) d base off))
  (if (eq? t 'bool)
      (append insns (list (asm-insn 'andi d d 1)))
      insns))

(define (emit-store* layout t base off src)
  (define m (store-mnemonic t))
  (define-values (pre s)
    (cond
      [(core-operand-preg? src) (values '() (core-operand-preg-name src))]
      [(core-operand-slot? src)
       (values (emit-load* layout t (core-p 'x29) src (core-i 0)) 'x29)]
      [else
       (define-values (is r) (value->reg src 'x29))
       (values is r)]))
  (append pre (emit-mem-access layout 'store m s base off)))

(define (emit-lea layout dst base off)
  (define d (preg! dst 'lea))
  (cond
    [(core-operand-slot? base)
     (define so (slot-off! layout (core-operand-slot-id base)))
     (cond
       [(core-operand-imm? off)
        (address+ d abi-sfp (+ so (core-operand-imm-value off)))]
       [(core-operand-preg? off)
        (define o (core-operand-preg-name off))
        (cond
          [(eq? d o)
           (append (address+ 'x31 abi-sfp so)
                   (list (asm-insn 'add d 'x31 o)))]
          [else
           (append (address+ d abi-sfp so)
                   (list (asm-insn 'add d d o)))])]
       [else (errorf 'emit "bad lea offset: ~a" off)])]
    [(core-operand-preg? base)
     (define b (core-operand-preg-name base))
     (cond
       [(core-operand-imm? off) (address+ d b (core-operand-imm-value off))]
       [(core-operand-preg? off)
        (list (asm-insn 'add d b (core-operand-preg-name off)))]
       [else (errorf 'emit "bad lea offset: ~a" off)])]
    [else (errorf 'emit "bad lea base: ~a" base)]))

;; ---------------------------------------------------------------------------
;; values

(define (value->reg x scratch)
  (cond
    [(core-operand-preg? x) (values '() (core-operand-preg-name x))]
    [(core-operand-imm? x)
     (values (list (asm-insn 'li scratch (core-operand-imm-value x))) scratch)]
    [(core-operand-global? x)
     (values (list (asm-insn 'la scratch
                             (asm-sym (core-operand-global-label x))))
             scratch)]
    [(core-operand-code? x)
     (values (list (asm-insn 'la scratch
                             (asm-sym (core-operand-code-label x))))
             scratch)]
    [else (errorf 'emit "expected value operand, got ~a" x)]))

(define (operand->reg layout type x scratch)
  (cond
    [(core-operand-slot? x)
     (values (emit-load* layout type (core-p scratch) x (core-i 0)) scratch)]
    [else (value->reg x scratch)]))

;; ---------------------------------------------------------------------------
;; address values and byte copies

(define (addr->scratch* layout x scratch)
  ;; Compute the address into an emitter scratch register and copy it there
  ;; even when the source operand is already a register, so loops never mutate
  ;; a live coloured register.
  (cond
    [(core-operand-preg? x)
     (define r (core-operand-preg-name x))
     (values (list (asm-insn 'addi scratch r 0)) scratch)]
    [(core-operand-slot? x)
     (define so (slot-off! layout (core-operand-slot-id x)))
     (values (address+ scratch abi-sfp so) scratch)]
    [else (errorf 'emit "expected address operand, got ~a" x)]))

(define (emit-copy-bytes layout dst src n)
  (define-values (dst-pre d) (addr->scratch* layout dst 'x31))
  (define-values (src-pre s) (addr->scratch* layout src 'x29))
  (append
   dst-pre src-pre
   (append*
    (for/list ([_ (in-range n)])
      (list (asm-insn 'lbu 'x30 s 0)
            (asm-insn 'sb 'x30 d 0)
            (asm-insn 'addi s s 1)
            (asm-insn 'addi d d 1))))))

(define (emit-zero-bytes layout dst n)
  (define-values (pre d) (addr->scratch* layout dst 'x31))
  (append
   pre
   (append* (for/list ([_ (in-range n)])
              (list (asm-insn 'sb 'x0 d 0)
                    (asm-insn 'addi d d 1))))))

