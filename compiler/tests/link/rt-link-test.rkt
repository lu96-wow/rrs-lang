#lang racket/base

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/port
         racket/string
         racket/vector
         "../../common/api.rkt"
         "../../driver.rkt"
         "../../backend/rv64/artifact.rkt"
         "../../backend/rv64/link.rkt"
         "../../lang/rt/interface.rkt")

(define src
  "(module (base) rt
     (struct Pair ((s64 a) (s64 b)))
     (define (s64 c) 5)
     (define (mk (s64 x)) Pair (make Pair (a x) (b (+ x 1))))
     (define (sum (Pair p)) s64 (+ (field-ref p a) (field-ref p b)))
     (provide Pair c mk sum))
   (module (app) rt
     (require (base))
     (define (recv (bool b)) s64 (if b 10 20))
     (lambda-ptr recvptr recv)
     (define (main) s64 (return (+ c (sum (mk 20)))))
     (entry main))")

(define-values (image iface artifact)
  (compile-rt-source/all src '<link-test>))
(check-true (bytes? image))
(check-true (> (bytes-length image) 0))
(check-true (rt-interface? iface))
(check-true (raw-artifact? artifact))
(check-equal? (rt-interface->datum iface)
              (rt-interface->datum (compile-rt-source/interface src '<link-test>)))
(check-equal? image (compile-rt-source src '<link-test>))

(check-equal? (raw-artifact-format-version artifact) 'rt-raw-artifact-v1)
(check-equal? (raw-artifact-target-profile artifact)
              (rt-interface-target-profile iface))
(define symbols (raw-artifact-symbols artifact))
(define (has-symbol-prefix? prefix)
  (for/or ([s (in-list symbols)])
    (define lbl (raw-symbol-label s))
    (define str (format "~a" (if (list? lbl) (if (pair? lbl) (car lbl) '()) lbl)))
    (and (>= (string-length str) (string-length prefix))
         (string=? (substring str 0 (string-length prefix)) prefix))))
(check-true (has-symbol-prefix? "rt_fn_"))
(check-true (has-symbol-prefix? "rt_global_"))
(check-true (has-symbol-prefix? "rt_call_desc_"))
(check-true (for/or ([s (in-list symbols)])
              (eq? (raw-symbol-kind s) 'function)))
(check-true (for/or ([s (in-list symbols)])
              (eq? (raw-symbol-kind s) 'descriptor)))
(define (has-symbol-name? name)
  (for/or ([s (in-list symbols)])
    (equal? (raw-symbol-label s) (list name))))
(for ([n (in-list '(rt_boot rt_halt rt_stack_overflow rt_stack_underflow
                    rt_memcpy rt_memmove rt_memset rt_trap
                    rt_arena_alloc rt_arena_alloc_slow))])
  (check-true (has-symbol-name? n)))

(define inits (raw-artifact-module-inits artifact))
(check-equal? (vector-length (rt-interface-modules iface))
              (length inits))
(check-true (for/or ([d (in-list inits)])
              (and (string? (raw-init-desc-init-label d))
                   (string-contains? (raw-init-desc-init-label d)
                                     "rt_module_init_"))))

(define relocs (raw-artifact-relocations artifact))
(check-true (pair? relocs))
(check-true (for/or ([r (in-list relocs)])
              (eq? (raw-relocation-kind r) 'data-address)))
(check-true (for/or ([r (in-list relocs)])
              (eq? (raw-relocation-kind r) 'code-target)))

;; artifact is deterministic and links to the same image
(define-values (_i2 _if2 artifact2)
  (compile-rt-source/all src '<link-test>))
(check-equal? artifact artifact2)
(check-equal? (link-raw-artifacts->image (list artifact)) image)
(check-equal? (link-raw-artifact->asm artifact)
              (link-raw-artifacts->asm (list artifact)))

;; duplicate symbols across artifacts are rejected
(check-exn exn:fail?
           (lambda () (link-raw-artifacts (list artifact artifact))))

;; file driver: read-module-file + default syntax injection + compile
(define tmp (make-temporary-file "lang-rt-driver-~a.rt"))
(call-with-output-file tmp #:exists 'truncate/replace
  (lambda (o)
    (write-string
     "(module (app) rt (define (main) s64 42) (entry main))\n"
     o)))
(define-values (fimg fiface fart) (compile-rt-file/all tmp))
(check-true (bytes? fimg))
(check-equal? fimg (compile-rt-source "(module (app) rt (define (main) s64 42) (entry main))" '<file>))
(check-equal? (rt-interface-entry fiface)
              (rt-interface-entry iface))
(check-true (raw-artifact? fart))
(delete-file tmp)

(printf "tests/link/rt-link: ok\n")
