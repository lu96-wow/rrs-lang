#lang racket/base

;; Flat image + boot + QEMU smoke test for the rebuilt backend.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/port
         racket/path
         "../../compiler/backend/api.rkt"
         "../../frontend/api.rkt")

(define b32 '(bnum 32 #t))
(define b8 '(bnum 8 #f))

(define (v i) (core-v i))
(define (s i) (core-s i))
(define (im n) (core-i n))
(define (c l) (core-c l))
(define (ins op src . args) (apply core-instr op src args))
(define (blk label instrs term) (make-core-block label instrs term #f))

(define (main-const-fun)
  (make-core-fun 'main 'main '() b32
                 (list (make-core-vreg 0 b32 'local "v" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'const #f (v 0) (im 42)))
                            (ins 'ret #f (v 0))))
                 #f))

(define (callee-fun)
  (make-core-fun 'callee 'callee
                 (list (make-core-param 0))
                 b32
                 (list (make-core-vreg 0 b32 'param "x" #f)
                       (make-core-vreg 1 b32 'local "r" #f))
                 (list (make-core-slot 0 b32 'param "x"))
                 'entry
                 (list (blk 'entry
                            (list (ins 'load #f b32 (v 0) (s 0) (im 0))
                                  (ins 'binop #f 'add (v 1) (v 0) (im 1)))
                            (ins 'ret #f (v 1))))
                 #f))

(define (call-main-fun)
  (make-core-fun 'main 'main '() b32
                 (list (make-core-vreg 0 b32 'local "arg" #f)
                       (make-core-vreg 1 b32 'local "r" #f)
                       (make-core-vreg 2 '(ptr b8) 'local "uart" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'const #f (v 0) (im 7))
                                  (ins 'call #f (v 1) (c 'callee) (v 0) 'ret0)
                                  (ins 'const #f (v 2) (im #x10000000))
                                  (ins 'store #f b8 (v 2) (im 0) (im 65))
                                  )
                            (ins 'ret #f (v 1))))
                 #f))

(define (module-image module #:image-init? [image-init? #f])
  (define result (run-module-backend module))
  (check-equal? (cadr (assq 'diagnostics (cdr result))) '())
  (define final-module (cadr (assq 'final (cdr result))))
  (define module-asm (cadr (assq 'asm (cdr result))))
  (define code-items
    (append (boot-items 'main 'halt #:image-init? image-init?)
            (asm-items module-asm)))
  (define data-items
    (append (boot-data-items) (emit-module-data final-module)))
  (make-image code-items data-items))

(define (run-qemu image)
  (define path
    (build-path (find-system-path 'temp-dir) "rt-compiler-core-qemu.bin"))
  (call-with-output-file path
    #:exists 'replace
    (lambda (out) (write-bytes (image->bytes image) out)))
  (define qemu-exe (or (find-executable-path "qemu-system-riscv64")
                       (error 'image-qemu "qemu-system-riscv64 not found")))
  (define-values (proc stdout stdin stderr)
    (parameterize ([subprocess-group-enabled #t])
      (subprocess #f #f #f
                  qemu-exe
                  "-machine" "virt"
                  "-nographic"
                  "-bios" "none"
                  "-kernel" (path->string path))))
  (close-output-port stdin)

  ;; Read both ports while the process runs; QEMU never exits on its own, so
  ;; stop it after the boot window and kill the whole process group.
  (define (spawn-reader port)
    (define result (box ""))
    (define done (make-semaphore))
    (thread (lambda ()
              (set-box! result
                        (with-handlers ([exn? (lambda (_e) "")])
                          (port->string port)))
              (semaphore-post done)))
    (cons result done))
  (define out-reader (spawn-reader stdout))
  (define err-reader (spawn-reader stderr))
  (define exited (make-semaphore))
  (thread (lambda ()
            (subprocess-wait proc)
            (semaphore-post exited)))
  (unless (sync/timeout 2 (semaphore-peek-evt exited))
    (when (eq? 'running (subprocess-status proc))
      (subprocess-kill proc #t))
    (subprocess-wait proc))
  (define (drain reader)
    (define result (car reader))
    (define done (cdr reader))
    (sync/timeout 5 (semaphore-peek-evt done))
    (unbox result))
  (string-append (drain out-reader) (drain err-reader)))

;; ---------------------------------------------------------------------------
;; main returns a constant: boot setup + return sequence

(define const-image
  (module-image (make-core-module 'm '() (list (main-const-fun)))))
(check-true (image? const-image))
(check-true (> (bytes-length (image->bytes const-image)) 0))
(define const-output (run-qemu const-image))
(check-regexp-match #rx"OK" const-output)

;; ---------------------------------------------------------------------------
;; main calls callee, writes 'A' to UART, then returns: call/frame/return

(define call-image
  (module-image (make-core-module 'm '()
                                  (list (call-main-fun) (callee-fun)))))
(define call-output (run-qemu call-image))
(check-regexp-match #rx"AOK" call-output)




;; ---------------------------------------------------------------------------
;; deep recursion crosses a segmented-stack overflow and returns via underflow

(define (rec-fun)
  (make-core-fun 'rec 'rec
                 (list (make-core-param 0))
                 b32
                 (list (make-core-vreg 0 b32 'param "n" #f)
                       (make-core-vreg 1 b32 'local "n-1" #f)
                       (make-core-vreg 2 b32 'local "r" #f))
                 (list (make-core-slot 0 b32 'param "n"))
                 'entry
                 (list
                  (blk 'entry
                       (list (ins 'load #f b32 (v 0) (s 0) (im 0)))
                       (ins 'brz #f (v 0) 'base 'rec))
                  (blk 'base
                       '()
                       (ins 'ret #f (im 0)))
                  (blk 'rec
                       (list (ins 'binop #f 'sub (v 1) (v 0) (im 1))
                             (ins 'call #f (v 2) (c 'rec) (v 1) 'ret1))
                       (ins 'ret #f (v 2))))
                 #f))

(define (deep-main-fun)
  (make-core-fun 'main 'main '() b32
                 (list (make-core-vreg 0 b32 'local "r" #f))
                 '() 'entry
                 (list (blk 'entry
                            (list (ins 'call #f (v 0) (c 'rec) (im 200) 'ret0))
                            (ins 'ret #f (v 0))))
                 #f))

(define deep-image
  (module-image (make-core-module 'm '()
                                  (list (deep-main-fun) (rec-fun)))))
(check-regexp-match #rx"OK" (run-qemu deep-image))


;; ---------------------------------------------------------------------------
;; typed AST -> lower -> core IR -> image -> QEMU

(define lower-callee-tf
  (make-typed-fun 'callee "callee"
                  (list (make-typed-formal 'x b32 "x"))
                  b32
                  (ast-return #f b32
                              (ast-prim #f b32 '+
                                        (list (ast-var #f b32 'x)
                                              (ast-literal #f b32 1))))
                  #f))
(define lower-callee-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x b32 'param "x"))
   (list (make-plan-slot 0 'x 'param b32 "x"))
   (list (make-plan-param 0 'x 0))
   '()))
(define lower-main-tf
  (make-typed-fun 'main "main" '() b32
                  (ast-return #f b32
                              (ast-call #f b32 'callee
                                        (list (ast-literal #f b32 7))))
                  #f))
(define lower-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'callee 'callee b32 (list b32)))
   '()))
(define-values (lower-callee-core lower-callee-diags)
  (lower-fun lower-callee-tf lower-callee-plan lower-decls))
(define-values (lower-main-core lower-main-diags)
  (lower-fun lower-main-tf (make-storage-plan '() '() '() '()) lower-decls))
(check-equal? lower-callee-diags '())
(check-equal? lower-main-diags '())
(define lower-core-module
  (make-core-module 'm '() (list lower-callee-core lower-main-core)))
(check-equal? (verify-core lower-core-module) '())
(define lower-image (module-image lower-core-module))
(check-regexp-match #rx"OK" (run-qemu lower-image))


;; ---------------------------------------------------------------------------
;; inline asm -> lower -> backend -> image -> QEMU

(define asm-b8 '(bnum 8 #f))
(define asm-uart-type (list 'ptr asm-b8))
(define asm-main-tf
  (make-typed-fun
   'main "main" '() 'void
   (ast-asm #f 'void
            (list (list 'uart 'temp #f asm-uart-type)
                  (list 'ch 'temp #f asm-b8))
            (list (list 'uart 'x31))
            '(:memory-write)
            (list (list '(li uart #x10000000) #f)
                  (list '(li ch 65) #f)
                  (list '(sb 0 uart ch) #f)))
   #f))
(define-values (asm-main-core asm-main-diags)
  (lower-fun asm-main-tf
             (make-storage-plan '() '() '() '())
             (make-rt-declarations 'm '() '())))
(check-equal? asm-main-diags '())
(define asm-core-module (make-core-module 'm '() (list asm-main-core)))
(check-equal? (verify-core asm-core-module) '())
(check-regexp-match #rx"AOK" (run-qemu (module-image asm-core-module)))


;; ---------------------------------------------------------------------------
;; aggregate struct: by-value arg copy, hidden sret return, field read

(define aggr-b32 b32)
(define aggr-point '(struct Point))
(define aggr-ptr-point (list 'ptr aggr-point))
(define aggr-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'mk 'mk aggr-point '())
         (make-fun-decl 'modify 'modify aggr-point (list aggr-point)))
   '()
   (list (make-struct-decl 'Point 8 4
                           (list (list 'x 0 aggr-b32)
                                 (list 'y 4 aggr-b32))))))
(define aggr-mk-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'sret 'sret aggr-ptr-point "sret"))
   '() (list 0)))
(define aggr-mk-tf
  (make-typed-fun 'mk "mk" '() aggr-point
                  (ast-return #f aggr-point
                              (ast-make #f aggr-point aggr-point
                                        (list (cons 'x (ast-literal #f aggr-b32 1))
                                              (cons 'y (ast-literal #f aggr-b32 2)))))
                  #f))
(define aggr-mod-plan
  (make-storage-plan
   '()
   (list (make-plan-slot 0 'p 'param aggr-point "p")
         (make-plan-slot 1 'sret 'sret aggr-ptr-point "sret"))
   (list (make-plan-param 0 'p 0))
   (list 1)))
(define aggr-mod-tf
  (make-typed-fun 'modify "modify"
                  (list (make-typed-formal 'p aggr-point "p"))
                  aggr-point
                  (ast-begin #f aggr-point
                             (list
                              (ast-set #f aggr-b32
                                       (place-field #f aggr-b32
                                                    (place-var #f aggr-point 'p) 'y)
                                       (ast-literal #f aggr-b32 7))
                              (ast-return #f aggr-point
                                          (ast-var #f aggr-point 'p))))
                  #f))
(define aggr-main-plan
  (make-storage-plan
   (list (make-plan-vreg 0 'x aggr-b32 'local "x")
         (make-plan-vreg 1 'y aggr-b32 'local "y")
         (make-plan-vreg 2 'sum aggr-b32 'local "sum"))
   (list (make-plan-slot 0 'p 'local aggr-point "p")
         (make-plan-slot 1 'q 'local aggr-point "q"))
   '() '()))
(define aggr-main-bindings
  (list
   (make-let-binding 'p aggr-point (ast-call #f aggr-point 'mk '()))
   (make-let-binding 'q aggr-point
                     (ast-call #f aggr-point 'modify
                               (list (ast-var #f aggr-point 'p))))
   (make-let-binding 'x aggr-b32
                     (ast-read #f aggr-b32
                               (place-field #f aggr-b32
                                            (place-var #f aggr-point 'p) 'y)))
   (make-let-binding 'y aggr-b32
                     (ast-read #f aggr-b32
                               (place-field #f aggr-b32
                                            (place-var #f aggr-point 'q) 'y)))
   (make-let-binding 'sum aggr-b32
                     (ast-prim #f aggr-b32 '+
                               (list (ast-var #f aggr-b32 'x)
                                     (ast-var #f aggr-b32 'y))))))
(define aggr-asm-bind '((uart temp #f (ptr (bnum 8 #f)))
                        (ch temp #f (bnum 8 #f))
                        (sum in sum (bnum 32 #t))))
(define aggr-asm
  (ast-asm #f 'void
           aggr-asm-bind
           '()
           '(:memory-write)
           (list (list '(li uart #x10000000) #f)
                 (list '(addi ch sum 65) #f)
                 (list '(sb 0 uart ch) #f))))
(define aggr-main-tf
  (make-typed-fun 'main "main" '() 'void
                  (ast-let #f 'void aggr-main-bindings
                           (ast-begin #f 'void
                                      (list aggr-asm
                                            (ast-return #f 'void #f))))
                  #f))
(define-values (aggr-mk-core aggr-mk-diags)
  (lower-fun aggr-mk-tf aggr-mk-plan aggr-decls))
(define-values (aggr-mod-core aggr-mod-diags)
  (lower-fun aggr-mod-tf aggr-mod-plan aggr-decls))
(define-values (aggr-main-core aggr-main-diags)
  (lower-fun aggr-main-tf aggr-main-plan aggr-decls))
(check-equal? aggr-mk-diags '())
(check-equal? aggr-mod-diags '())
(check-equal? aggr-main-diags '())
(define aggr-core-module
  (make-core-module 'm '() (list aggr-main-core aggr-mk-core aggr-mod-core)))
(check-equal? (verify-core aggr-core-module) '())
(check-regexp-match #rx"JOK" (run-qemu (module-image aggr-core-module)))


;; ---------------------------------------------------------------------------
;; aggregate global initialization via #%image-init

(define g-point (list 'struct 'Point))
(define g-ptr-point (list 'ptr g-point))
(define g-b32 b32)
(define g-decls
  (make-rt-declarations
   'm
   (list (make-fun-decl 'main 'main 'void '()))
   (list (make-global-decl 'g 'g g-point))
   (list (make-struct-decl 'Point 8 4
                           (list (list 'x 0 g-b32)
                                 (list 'y 4 g-b32))))))
(define g-init
  (ast-make #f g-point g-point
            (list (cons 'x (ast-literal #f g-b32 5))
                  (cons 'y (ast-literal #f g-b32 6)))))
(define g-typed-module
  (make-rt-module 'm
                  (list (make-rt-global 'g 'g g-point g-init))
                  (list
                   (make-typed-fun
                    'main "main" '() 'void
                    (ast-let #f 'void
                             (list (make-let-binding
                                    'x g-b32
                                    (ast-read #f g-b32
                                              (place-field #f g-b32
                                                           (place-var #f g-point 'g) 'y))))
                             (ast-begin #f 'void
                                        (list
                                         (ast-asm #f 'void
                                                  '((uart temp #f (ptr (bnum 8 #f)))
                                                    (ch temp #f (bnum 8 #f))
                                                    (x in x (bnum 32 #t)))
                                                  '()
                                                  '(:memory-write)
                                                  (list (list '(li uart #x10000000) #f)
                                                        (list '(addi ch x 65) #f)
                                                        (list '(sb 0 uart ch) #f)))
                                         (ast-return #f 'void #f))))
                    #f))))
(define g-plan-module
  (make-storage-plan-module
   (list (list 'main
               (make-storage-plan
                (list (make-plan-vreg 0 'x g-b32 'local "x"))
                '() '() '())))))
(define-values (g-core g-diags)
  (lower-typed-module g-typed-module g-decls g-plan-module
                      #:entry-function (make-entry-function 'main 'main)
                      #:image-init? #t))
(check-equal? g-diags '())
(check-true (ormap (lambda (f) (eq? (core-fun-label f) '#%image-init))
                   (core-module-funs g-core)))
(check-equal? (verify-core g-core) '())
(check-regexp-match #rx"GOK"
                    (run-qemu (module-image g-core #:image-init? #t)))

;; image-init disabled: function is not emitted
(define-values (g-core-noinit g-diags-noinit)
  (lower-typed-module g-typed-module g-decls g-plan-module
                      #:entry-function (make-entry-function 'main 'main)
                      #:image-init? #f))
(check-equal? g-diags-noinit '())
(check-false (ormap (lambda (f) (eq? (core-fun-label f) '#%image-init))
                    (core-module-funs g-core-noinit)))

(printf "tests/core/image-qemu: ok\n")
