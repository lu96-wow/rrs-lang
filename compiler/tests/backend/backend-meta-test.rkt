#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/vector
         "../../common/api.rkt"
         "../../abi/api.rkt"
         "../../lang/rt/ast.rkt"
         "../../backend/rv64/frame.rkt"
         "../../backend/rv64/metadata.rkt"
         "../../backend/rv64/runtime-abi.rkt"
         "../../backend/rv64/asm.rkt"
         "../../backend/rv64/codegen.rkt"
         "../../backend/rv64/target.rkt"
         "../../backend/rv64/image.rkt")

;; frame-builder: explicit slot classes and frame descriptor
(define fb (make-frame-builder 2 6))
(check-equal? (frame-param-offset 0) (+ abi-frame-header-bytes 0))
(check-equal? (frame-param-offset 1) (+ abi-frame-header-bytes 8))
(define idx2 (frame-alloc-slot! fb 'value))
(define idx3 (frame-alloc-slot! fb 'ptr))
(define fd (finish-frame-builder fb 128))
(check-equal? (frame-desc-size fd) 128)
(check-equal? (frame-desc-nparams fd) 2)
(check-equal? (frame-desc-used-slots fd) 4)
(check-equal? (frame-desc-capacity fd) 6)
(check-equal? (vector->list (frame-desc-slot-classes fd))
              '(raw raw value ptr))
(check-equal? (frame-slot-offset idx2) (+ abi-frame-header-bytes (* 8 idx2)))
(check-true (regexp-match? #rx"slot capacity exhausted"
                           (with-handlers ([exn? exn-message])
                             (frame-alloc-slot! (make-frame-builder 0 0) 'raw))))
(check-true (regexp-match? #rx"slot-class"
                           (with-handlers ([exn? exn-message])
                             (frame-alloc-slot! (make-frame-builder 0 1) 'tagged))))

;; code-desc -> rodata rich data/labels
(define cd (make-code-desc 'add 'rt_fn_add fd))
(define rich (code-desc->rich-data cd))
(define labels (code-desc->labels cd))
(check-not-false (member '(param_slots add) labels))
(check-not-false (member '(code_map add) labels))
(check-not-false (member '(code_desc_name add) labels))
(check-not-false (member '(code_desc add) labels))
(check-true (ormap (lambda (x) (and (pair? x)
                                    (eq? (car x) 'label)
                                    (equal? (cdr x) '(code_desc add))))
                   rich))
(check-not-false (member '(b64 (rt_fn_add)) rich))
(check-not-false (member '(b64 128) rich))
(check-not-false (member '(utf-stringz "add") rich))

;; runtime helper labels are centralized
(check-equal? (runtime-label 'boot) 'rt_boot)
(check-equal? (runtime-label 'halt) 'rt_halt)
(check-equal? (runtime-label 'stack-overflow) 'rt_stack_overflow)
(check-true (runtime-label? 'stack-overflow))
(check-false (runtime-label? 'unknown-helper))

;; rt asm carries code descriptors in rodata; flat image includes code+rodata
(define prog
  (rt-program 'main
              (vector
               (rt-function 'main #() 's64
                            (vector (rt-return (rt-int 7)))))))
(define asm (compile-rt-program/asm prog))
(check-true (asm-program? asm))
(check-true (ormap (lambda (x)
                     (and (pair? x)
                          (eq? (car x) 'label)
                          (equal? (cdr x) '(code_desc main))))
                   (asm-program-rich-data asm)))
(check-not-false (member '(code_desc main)
                         (asm-program-rodata-labels asm)))
(define img (rv64-image-bytes asm))
(check-true (>= (bytes-length img)
                (- rv64-image-rodata-start rv64-image-code-start)))


;; conditional branches and unconditional jumps use explicit long forms
(define prog-if
  (rt-program 'main
              (vector
               (rt-function 'main #() 's64
                            (vector
                             (rt-if (rt-bool #t)
                                    (rt-return (rt-int 1))
                                    (rt-return (rt-int 2))))))))
(define asm-if (compile-rt-program/asm prog-if))
(define items-if (asm-program-program-items asm-if))
(check-not-false (ormap (lambda (x) (and (pair? x) (eq? (car x) 'branch-jal))) items-if))
(check-not-false (ormap (lambda (x) (and (pair? x) (eq? (car x) 'jump-auipc-jalr))) items-if))
(check-false (ormap (lambda (x) (and (pair? x) (memq (car x) '(beqz blt j)))) items-if))

(printf "tests/backend/backend-meta: ok\n")
