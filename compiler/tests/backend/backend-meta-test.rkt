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
         "../../backend/rt/compile.rkt"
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
(check-not-false (member '(frame_layout add) labels))
(check-not-false (member '(code_desc add) labels))
(check-true (ormap (lambda (x) (and (pair? x)
                                    (eq? (car x) 'label)
                                    (equal? (cdr x) '(code_desc add))))
                   rich))
(check-not-false (member '(b64 (rt_fn_add)) rich))
(check-not-false (member '(b64 128) rich))
(check-not-false (member '(utf-stringz "add") rich))
(check-not-false (member '(label frame_layout add) rich))
(check-not-false (member '(b64 (frame_layout add)) rich))

;; frame-layout slot-class windows
(define-values (raw-win ptr-win value-win) (frame-desc-class-windows fd))
(check-equal? raw-win '(0 . 2))
(check-equal? ptr-win '(3 . 1))
(check-equal? value-win '(2 . 1))
;; non-contiguous class vectors are rejected rather than silently encoded
(check-true
 (with-handlers ([exn? (lambda (e)
                         (regexp-match? #rx"not contiguous" (exn-message e)))])
   (frame-desc-class-windows
    (frame-desc 64 0 3 3 #(raw ptr raw)))))

;; linked code-desc points at its frame-layout descriptor
(define code-desc-label-pos
  (for/first ([x (in-list rich)]
              [i (in-naturals)]
              #:when (equal? x '(label code_desc add)))
    i))
(check-not-false code-desc-label-pos)
;; code-desc header is 8 words: entry, frame-size, nparam, param-slots,
;; flags, code-map, name, frame-layout.
(check-equal? (length (drop rich (+ code-desc-label-pos 1))) 8)
(check-equal? (last (drop rich (+ code-desc-label-pos 1)))
              '(b64 (frame_layout add)))

;; runtime helper labels are centralized
(check-equal? (runtime-label 'boot) 'rt_boot)
(check-equal? (runtime-label 'halt) 'rt_halt)
(check-equal? (runtime-label 'stack-overflow) 'rt_stack_overflow)
(check-equal? (runtime-label 'stack-underflow) 'rt_stack_underflow)
(check-true (runtime-label? 'stack-overflow))
(check-false (runtime-label? 'unknown-helper))
(check-false (runtime-label? 'gc-collect))
(check-false (runtime-label? 'boundary-call))

;; rt asm carries code descriptors in rodata; flat image includes code+rodata
(define prog
  (rt-program 'main
              (vector
               (rt-function 'main #() 's64
                            (vector (rt-return (rt-int 7 's64)))))
              #() #()))
(define asm (compile-rt-program/asm prog))
(check-true (asm-program? asm))
(check-true (ormap (lambda (x)
                     (and (pair? x)
                          (eq? (car x) 'label)
                          (equal? (cdr x) '(code_desc main))))
                   (asm-program-rich-data asm)))
(check-not-false (member '(frame_layout main)
                         (asm-program-rodata-labels asm)))
(check-not-false (member '(code_desc main)
                         (asm-program-rodata-labels asm)))
(check-not-false (member 'rt_stack_overflow
                         (asm-program-defined-labels asm)))
(check-not-false (member 'rt_stack_underflow
                         (asm-program-defined-labels asm)))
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
                                    (rt-return (rt-int 1 's64))
                                    (rt-return (rt-int 2 's64))))))
              #() #()))
(define asm-if (compile-rt-program/asm prog-if))
(define items-if (asm-program-program-items asm-if))
(check-not-false (ormap (lambda (x) (and (pair? x) (eq? (car x) 'branch-jal))) items-if))
(check-not-false (ormap (lambda (x) (and (pair? x) (eq? (car x) 'jump-auipc-jalr))) items-if))
(check-false (ormap (lambda (x) (and (pair? x) (memq (car x) '(beqz blt j)))) items-if))

;; data/bss global segments, module init functions, and start wrapper
(define g1 (rt-global 'g1 's64 (rt-int 10 's64)))
(define g0 (rt-global 'g0 's64 (rt-int 0 's64)))
(define g2 (rt-global 'g2 's64
                      (rt-prim '+ 's64 (vector (rt-global-ref 'g1 's64)
                                          (rt-int 5 's64)))))
(define lib-module (rt-module '(lib) 'rt_module_init_lib (vector g1 g0 g2) #() #()))
(define global-main
  (rt-function 'main #() 's64
               (vector (rt-return (rt-global-ref 'g1 's64)))))
(define global-prog
  (rt-program 'main
              (vector global-main)
              (vector g1 g0 g2)
              (vector lib-module)))
(define global-asm (compile-rt-program/asm global-prog))
(check-not-false (member '(rt_global g1) (asm-program-data-labels global-asm)))
(check-not-false (member '(rt_global g0) (asm-program-bss-labels global-asm)))
(check-not-false (member '(rt_global g2) (asm-program-bss-labels global-asm)))
(check-not-false (member '(b64 10) (asm-program-data-rich-data global-asm)))
(check-not-false (member '(label rt_global g1)
                         (asm-program-data-rich-data global-asm)))

;; built-in type-desc table in rodata
(check-not-false (member '(type_desc_table)
                         (asm-program-rodata-labels asm)))
(check-not-false (member '(type_desc pair)
                         (asm-program-rodata-labels asm)))
(check-not-false (member '(type_desc_name closure)
                         (asm-program-rodata-labels asm)))
(check-not-false (member '(label type_desc_table)
                         (asm-program-rich-data asm)))
(check-not-false (member '(b64 (type_desc pair))
                         (asm-program-rich-data asm)))
(define closure-td
  (for/first ([e (in-list (builtin-type-desc-entries))]
              #:when (eq? (list-ref e 4) 'closure))
    e))
(check-equal? closure-td '(7 6 1 -2 closure))
(check-not-false (member '(label rt_global g2)
                         (asm-program-bss-items global-asm)))
(check-not-false (member '(reserve 8) (asm-program-bss-items global-asm)))
(check-not-false (member '(code_desc rt_module_init_lib)
                         (asm-program-rodata-labels global-asm)))
(check-not-false (member '(code_desc %rt-start)
                         (asm-program-rodata-labels global-asm)))
(define global-img (rv64-image-bytes global-asm))
(define data-off (- rv64-image-data-start rv64-image-code-start))
(check-true (>= (bytes-length global-img) (+ data-off 8)))
;; little-endian b64 value 10 at data start
(check-equal? (bytes-ref global-img data-off) 10)
(check-equal? (bytes-ref global-img (+ data-off 1)) 0)

(printf "tests/backend/backend-meta: ok\n")
