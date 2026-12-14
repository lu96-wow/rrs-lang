#lang racket/base

;; Frame layout + emit tests for the rebuilt backend.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../core/api.rkt")

(define b32 '(bnum 32 #t))
(define b64 '(bnum 64 #t))

(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (c l) (core-c l))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))

(define (make-test-fun vreg-types blocks [entry 'entry] [slots '()] [params '()])
  (define vregs
    (for/list ([t (in-list vreg-types)] [i (in-naturals)])
      (make-core-vreg i t 'local (string->symbol (format "v~a" i)) #f)))
  (make-core-fun 'f 'f params (if (null? vreg-types) 'void (car vreg-types))
                 vregs slots entry blocks #f))

(define (find-insn items pred)
  (findf (lambda (x) (and (asm-insn? x) (pred x))) items))

;; ---------------------------------------------------------------------------
;; frame layout: no slots

(define loop-fun
  (make-test-fun
   (list b32 'bool)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 0)))
         (ins 'jump #f 'head))
    (blk 'head
         (list (ins 'cmp #f 'lt (v 1) (v 0) (im 10)))
         (ins 'brz #f (v 1) 'body 'exit))
    (blk 'body
         (list (ins 'binop #f 'add (v 0) (v 0) (im 1)))
         (ins 'jump #f 'head))
    (blk 'exit
         '()
         (ins 'ret #f (v 0))))))

(define loop-backend (run-backend loop-fun))
(define loop-final (cadr (assq 'final (cdr loop-backend))))
(check-equal? (cadr (assq 'diagnostics (cdr loop-backend))) '())

(define loop-layout (frame-fun loop-final))
(check-equal? (frame-layout-align loop-layout) 8)
(check-equal? (frame-layout-size loop-layout) 24)
(check-equal? (frame-layout-header loop-layout) 24)
(check-equal? (frame-layout-params loop-layout) '())
(check-equal? (frame-layout-slots loop-layout) '())
(check-equal? (frame-layout-ptr loop-layout) '(24 0))
(check-equal? (frame-layout-raw loop-layout) '(24 0 0))
(check-equal? (frame-layout-val loop-layout) '(24 0))
(check-equal? (frame-layout->layout loop-layout)
              '(layout (size 24) (align 8) (ptr (24 0)) (raw (24 0 0)) (val (24 0))
                       (n-param 0) (params ())
                       (flags (sret? #f) (all-value-init? #t) (has-raw? #f))))

;; ---------------------------------------------------------------------------
;; frame layout: raw spill slots

(define spill-final
  (make-core-fun 'f 'f '() b32 '()
                 (list (make-core-slot 0 b32 'spill "s0")
                       (make-core-slot 1 b32 'spill "s1")
                       (make-core-slot 2 b32 'spill "s2"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'store #f b32 (s 0) (im 0) (core-p 'x8)))
                            (ins 'ret #f (s 2))))
                 #f))
(define spill-layout (frame-fun spill-final))
(check-equal? (frame-layout-slots spill-layout)
              '((0 24) (1 28) (2 32)))
(check-equal? (frame-layout-ptr spill-layout) '(24 0))
(check-equal? (frame-layout-raw spill-layout) '(24 12 2))
(check-equal? (frame-layout-val spill-layout) '(40 0))
(check-equal? (frame-layout-size spill-layout) 40)

;; ---------------------------------------------------------------------------
;; frame layout: param first, val region after raw

(define mixed-final
  (make-core-fun 'f 'f
                 (list (make-core-param 0 b32 'x))
                 b32
                 '()
                 (list (make-core-slot 0 b32 'param "x")
                       (make-core-slot 1 'val 'local "q")
                       (make-core-slot 2 b64 'local "n"))
                 'entry
                 (list (blk 'entry '() (ins 'ret #f #f)))
                 #f))
(define mixed-layout (frame-fun mixed-final))
(check-equal? (frame-layout-params mixed-layout) '((0 24 raw 4 4)))
(check-equal? (frame-layout-param-offset mixed-layout 0) 24)
(check-equal? (frame-layout-slot-offset mixed-layout 0) 24)
(check-equal? (frame-layout-slot-offset mixed-layout 2) 32)
(check-equal? (frame-layout-slot-offset mixed-layout 1) 40)
(check-equal? (frame-layout-ptr mixed-layout) '(24 0))
(check-equal? (frame-layout-raw mixed-layout) '(24 16 2))
(check-equal? (frame-layout-val mixed-layout) '(40 1))
(check-equal? (frame-layout-align mixed-layout) 8)
(check-equal? (frame-layout-size mixed-layout) 48)
(check-equal? (frame-layout->layout mixed-layout)
              '(layout (size 48) (align 8)
                       (ptr (24 0)) (raw (24 16 2)) (val (40 1))
                       (n-param 1)
                       (params ((0 24 raw 4 4)))
                       (flags (sret? #f) (all-value-init? #f) (has-raw? #t))))

;; ---------------------------------------------------------------------------
;; frame layout: ptr region, hidden sret param, val region

(define ptr-sret-final
  (make-core-fun 'f 'f
                 (list (make-core-param 0 b32 'x)
                       (make-core-param 1 '(ptr b32) 'sret))
                 'void
                 '()
                 (list (make-core-slot 0 b32 'param "x")
                       (make-core-slot 1 '(ptr b32) 'sret "sret")
                       (make-core-slot 2 '(ptr b32) 'ptr "p")
                       (make-core-slot 3 'val 'local "q"))
                 'entry
                 (list (blk 'entry '() (ins 'ret #f #f)))
                 #f))
(define ptr-sret-layout (frame-fun ptr-sret-final))
(check-equal? (frame-layout-slot-offset ptr-sret-layout 2) 24)
(check-equal? (frame-layout-slot-offset ptr-sret-layout 0) 32)
(check-equal? (frame-layout-slot-offset ptr-sret-layout 1) 40)
(check-equal? (frame-layout-slot-offset ptr-sret-layout 3) 48)
(check-equal? (frame-layout-ptr ptr-sret-layout) '(24 1))
(check-equal? (frame-layout-raw ptr-sret-layout) '(32 16 2))
(check-equal? (frame-layout-val ptr-sret-layout) '(48 1))
(check-equal? (frame-layout-size ptr-sret-layout) 56)
(check-equal? (frame-layout-params ptr-sret-layout)
              '((0 32 raw 4 4) (1 40 sret 8 8)))
(check-equal? (frame-layout->layout ptr-sret-layout)
              '(layout (size 56) (align 8)
                       (ptr (24 1)) (raw (32 16 2)) (val (48 1))
                       (n-param 1)
                       (params ((0 32 raw 4 4) (1 40 sret 8 8)))
                       (flags (sret? #t) (all-value-init? #f) (has-raw? #t))))

;; `val` cannot be register-allocated (rt-abi RTA7)
(define val-vreg-fun
  (make-core-fun 'f 'f '() 'val
                 (list (make-core-vreg 0 'val 'local "v" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'const #f (v 0) (im 0)))
                            (ins 'ret #f (v 0))))
                 #f))
(check-true (pair? (verify-core (make-core-module 'm '() (list val-vreg-fun)))))

;; ---------------------------------------------------------------------------
;; emit: branch, jump, return

(define loop-frame-map
  (frame-module (make-core-module 'm '() (list loop-final))))
(define loop-asm (emit-module (make-core-module 'm '() (list loop-final))
                              loop-frame-map))
(check-true (asm? loop-asm))
(define loop-items (asm-items loop-asm))
(check-not-false (member (asm-label 'f) loop-items))
(check-not-false (member (asm-label '(f entry)) loop-items))
(check-not-false (member (asm-insn 'j (asm-sym '(f head))) loop-items))
(check-not-false (member (asm-insn 'j (asm-sym '(f exit))) loop-items))
(check-not-false (find-insn loop-items
                             (lambda (i) (eq? (asm-insn-mnemonic i) 'beq))))
;; brz carries both targets explicitly: branch to body, then jump to exit.
(check-not-false
 (find-insn loop-items
            (lambda (i)
              (and (eq? (asm-insn-mnemonic i) 'beq)
                   (equal? (list-ref (asm-insn-operands i) 2)
                           (asm-sym '(f body)))))))
(check-not-false (member (asm-insn 'ld 'x30 'x27 0) loop-items))
(check-not-false (member (asm-insn 'ld 'x31 'x27 16) loop-items))
(check-not-false (member (asm-insn 'add 'x27 'x23 'x31) loop-items))
(check-not-false (member (asm-insn 'jalr 'x0 'x30 0) loop-items))

;; ---------------------------------------------------------------------------
;; emit: store from a slot source

(define store-final
  (make-core-fun 'f 'f '() 'void '()
                 (list (make-core-slot 0 b32 'local "x")
                       (make-core-slot 1 b32 'local "y"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'store #f b32 (s 1) (im 0) (s 0)))
                            (ins 'ret #f #f)))
                 #f))
(check-equal? (verify-final store-final) '())
(define store-layout (frame-fun store-final))
(define store-items
  (asm-items
   (emit-module (make-core-module 'm '() (list store-final))
                (frame-module (make-core-module 'm '() (list store-final))))))
(check-not-false (member (asm-insn 'lw 'x29 'x27 24) store-items))
(check-not-false (member (asm-insn 'sw 'x29 'x27 28) store-items))

;; ---------------------------------------------------------------------------
;; emit: immediate store source and immediate return

(define store-imm-final
  (make-core-fun 'f 'f '() 'void '()
                 (list (make-core-slot 0 b32 'local "x"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'store #f b32 (s 0) (im 0) (im 7)))
                            (ins 'ret #f #f)))
                 #f))
(check-equal? (verify-final store-imm-final) '())
(define store-imm-items
  (asm-items
   (emit-module (make-core-module 'm '() (list store-imm-final))
                (frame-module (make-core-module 'm '() (list store-imm-final))))))
(check-not-false (member (asm-insn 'li 'x29 7) store-imm-items))
(check-not-false (member (asm-insn 'sw 'x29 'x27 24) store-imm-items))

(define ret-imm-final
  (make-core-fun 'f 'f '() b32 '() '() 'entry
                 (list (blk 'entry '() (ins 'ret #f (im 42))))
                 #f))
(check-equal? (verify-final ret-imm-final) '())
(define ret-imm-items
  (asm-items
   (emit-module (make-core-module 'm '() (list ret-imm-final))
                (frame-module (make-core-module 'm '() (list ret-imm-final))))))
(check-not-false (member (asm-insn 'li 'x10 42) ret-imm-items))

;; ---------------------------------------------------------------------------
;; emit: globals

(define global-final
  (make-core-fun 'f 'f '() b32 '()
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'global-get #f (core-p 'x8) (core-g 'g))
                                  (ins 'global-set #f (core-g 'g) (core-p 'x8)))
                            (ins 'ret #f (core-p 'x8))))
                 #f))
(check-equal? (verify-final global-final) '())
(define global-module
  (make-core-module 'm (list (make-core-global 'g b32 (core-i 0)))
                    (list global-final)))
(define global-items
  (asm-items (emit-module global-module (frame-module global-module))))
(check-not-false (member (asm-insn 'la 'x31 (asm-sym 'g)) global-items))
(check-not-false (member (asm-insn 'lw 'x8 'x31 0) global-items))
(check-not-false (member (asm-insn 'sw 'x8 'x31 0) global-items))

;; ---------------------------------------------------------------------------
;; emit: call expansion, slots, callee layout

(define call-fun
  (make-test-fun
   (list b32 b32 b32)
   (list
    (blk 'entry
         (list (ins 'const #f (v 0) (im 1))
               (ins 'const #f (v 1) (im 2))
               (ins 'call #f (v 2) (c 'callee) (v 0) 'ret0)
               (ins 'binop #f 'add (v 1) (v 1) (v 2)))
         (ins 'ret #f (v 1))))))

(define call-live-info (liveness call-fun (build-cfg call-fun)))
(define call-alloc
  (make-allocation '() '(0 1 2) '()
                   '((k 16) (nodes 3) (colored 0) (spilled 3))))
(define call-spill-map (spill-slots call-fun call-alloc (liveness call-fun (build-cfg call-fun)) '()))
(define call-final
  (materialize-fallback-fun call-fun call-live-info call-alloc call-spill-map))
(check-equal? (verify-final call-final) '())

;; A final callee with one b32 parameter in slot 0.
(define callee-final
  (make-core-fun 'callee 'callee
                 (list (make-core-param 0 b32 'x))
                 b32
                 '()
                 (list (make-core-slot 0 b32 'param "x"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'load #f b32 (core-p 'x8) (s 0) (im 0)))
                            (ins 'ret #f (core-p 'x8))))
                 #f))
(check-equal? (verify-final callee-final) '())

(define call-module (make-core-module 'm '() (list call-final callee-final)))
(define call-frame-map (frame-module call-module))
(define call-layout (frame-map-layout call-frame-map 'f))
(define callee-layout (frame-map-layout call-frame-map 'callee))
(check-equal? (frame-layout-size call-layout) 32)
(check-equal? (frame-layout-param-offset callee-layout 0) 24)

(define call-asm (emit-module call-module call-frame-map))
(define call-items (asm-items call-asm))
(define call-image (make-image call-items '()))
(check-false
 (ormap (lambda (row)
          (define label (car row))
          (and (pair? label) (eq? (car label) 'layout)))
        (image-symbols call-image)))
(check-not-false (member (asm-label 'f) call-items))
(check-not-false (member (asm-label 'callee) call-items))
(check-not-false (member (asm-label '(f ret0)) call-items))

;; frame setup: x30 = sfp + self-size; header fields; parent seg
(check-not-false (member (asm-insn 'addi 'x30 'x27 32) call-items))
(check-not-false (member (asm-insn 'sd 'x31 'x30 0) call-items))
;; layout data is not emitted into the image yet; SFP[1] gets a null placeholder
(check-not-false (member (asm-insn 'sd 'x0 'x30 8) call-items))
(check-false (member (asm-insn 'sd 'x31 'x30 8) call-items))
(check-not-false (member (asm-insn 'sd 'x31 'x30 16) call-items))
(check-not-false (member (asm-insn 'sub 'x31 'x27 'x23) call-items))
(check-false
 (member (asm-insn 'la 'x31 (asm-sym (list 'layout 'callee))) call-items))

;; argument: rematerialized const 1 -> x29 -> callee param slot at x30+24
(check-not-false (member (asm-insn 'li 'x29 1) call-items))
(check-not-false (member (asm-insn 'sw 'x29 'x30 24) call-items))

;; switch sfp, jump to callee, then return label and dst slot
(check-not-false (member (asm-insn 'addi 'x27 'x30 0) call-items))
(check-not-false (member (asm-insn 'j (asm-sym 'callee)) call-items))
(check-not-false (member (asm-insn 'sw 'x10 'x27 28) call-items))

;; callee itself loads its parameter and returns it.
(check-not-false (member (asm-insn 'lw 'x8 'x27 24) call-items))
(check-not-false (member (asm-insn 'addi 'x10 'x8 0) call-items))

;; Whole-module pipeline returns final module + frame map + asm.
(define module-backend
  (run-module-backend (make-core-module 'm '() (list loop-fun))))
(check-equal? (cadr (assq 'diagnostics (cdr module-backend))) '())
(check-true (asm? (cadr (assq 'asm (cdr module-backend)))))
(check-true (frame-map? (cadr (assq 'frame-map (cdr module-backend)))))

(define callee-core
  (make-core-fun 'callee 'callee
                 (list (make-core-param 0 b32 'x))
                 b32
                 (list (make-core-vreg 0 b32 'param "x" #f))
                 (list (make-core-slot 0 b32 'param "x"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'load #f b32 (v 0) (s 0) (im 0)))
                            (ins 'ret #f (v 0))))
                 #f))
(define call-module-backend
  (run-module-backend (make-core-module 'm '() (list call-fun callee-core))))
(check-equal? (cadr (assq 'diagnostics (cdr call-module-backend))) '())
(check-not-false
 (member (asm-insn 'j (asm-sym 'callee))
         (asm-items (cadr (assq 'asm (cdr call-module-backend))))))

(printf "tests/core/frame-emit: ok\n")
