#lang racket/base

;; L1 symbol-connection contract tests: exports/imports shapes, validation,
;; unresolved/undeclared imports, ABI mismatch, and section-anchor handling.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/backend/api.rkt")

(define abi (make-code-abi 24 24 '() (make-code-ret 'raw 8)))
(define abi2 (make-code-abi 32 24
                            (list (make-code-abi-param 0 24 'raw 8 8))
                            (make-code-ret 'void)))

(define code-section-a
  (make-section 'code-a 'code 4
                (list (asm-label '(a main))
                      (asm-insn 'addi 'x0 'x0 0)
                      (asm-label '(a boot))
                      (asm-insn 'addi 'x0 'x0 0))))
(define artifact-a
  (make-world-artifact
   'a
   (list code-section-a)
   (list (make-code-export '(a main) abi)
         (make-code-export '(a boot) abi))
   '()))

(define code-section-b
  (make-section 'code-b 'code 4
                (list (asm-label '(b main))
                      (asm-insn 'j (asm-sym '(a main))))))
(define artifact-b
  (make-world-artifact
   'b
   (list code-section-b)
   '()
   (list (make-code-import '(a main) abi))))

(check-equal? (validate-world-artifact artifact-a) artifact-a)
(define table (validate-world-links (list artifact-a artifact-b)))
(check-equal? (car table) 'world-link-table)
(check-equal? (length (cadr (assq 'imports (cdr table)))) 1)

;; round-trip file serialization
(define s (world-artifact->string artifact-b))
(check-equal? (string->world-artifact s) artifact-b)

(define (link-fail . artifacts)
  (with-handlers ([exn:fail? (lambda (e) e)])
    (validate-world-links artifacts)
    #f))

;; unresolved import
(define bad-unresolved
  (make-world-artifact
   'b
   (list (make-section 'code-b 'code 4 (list (asm-label '(b main)))))
   '()
   (list (make-code-import '(a missing) abi))))
(check-true (exn? (link-fail artifact-a bad-unresolved)))

;; import ABI mismatch
(define bad-abi
  (make-world-artifact
   'b
   (list (make-section 'code-b 'code 4 (list (asm-label '(b main)))))
   '()
   (list (make-code-import '(a main) abi2))))
(check-true (exn? (link-fail artifact-a bad-abi)))

;; duplicate export across artifacts
(define dup-export
  (make-world-artifact
   'c
   (list (make-section 'code-c 'code 4 (list (asm-label '(a main)))))
   (list (make-code-export '(a main) abi))
   '()))
(check-true (exn? (link-fail artifact-a dup-export)))

;; cross-artifact reference without import declaration
(define undeclared-ref
  (make-world-artifact
   'b
   (list (make-section 'code-b 'code 4
                       (list (asm-label '(b main))
                             (asm-insn 'j (asm-sym '(a main))))))
   '()
   '()))
(check-true (exn? (link-fail artifact-a undeclared-ref)))

;; self-import
(define self-import
  (make-world-artifact
   'a
   (list code-section-a)
   (list (make-code-export '(a main) abi)
         (make-code-export '(a boot) abi))
   (list (make-code-import '(a main) abi))))
(check-true (exn? (link-fail self-import)))

;; data import size/alignment mismatch
(define data-a
  (make-world-artifact
   'a
   (list (make-section 'data-a 'data 8
                       (list (asm-label '(a g)) (list 'value 8 0))))
   (list (make-data-export '(a g) 8 8))
   '()))
(define data-b-bad
  (make-world-artifact
   'b
   (list (make-section 'code-b 'code 4 (list (asm-label '(b main)))))
   '()
   (list (make-data-import '(a g) 4 4))))
(check-true (exn? (link-fail data-a data-b-bad)))

;; section-anchor export/import compatibility
(define anchor-a
  (make-world-artifact
   'a
   (list (make-section 'arena 'data 16
                       (list (list 'align 16)
                             (list 'reserve 64))))
   (list (make-anchor-export '(a arena-start) 'arena 'start))
   '()))
(check-equal? (validate-world-links (list anchor-a))
              '(world-link-table
                (exports (((a arena-start) a section-anchor)))
                (imports ())))
(define anchor-b
  (make-world-artifact
   'b
   (list (make-section 'code-b 'code 4 (list (asm-label '(b main)))))
   '()
   (list (make-anchor-import '(a arena-start) 'arena 'start))))
(check-equal? (validate-world-links (list anchor-a anchor-b))
              '(world-link-table
                (exports (((a arena-start) a section-anchor)))
                (imports ((b (a arena-start) a)))))

;; GC/control/boundary metadata is not part of code ABI equality: the shape
;; only contains raw frame/param/ret fields.
(check-equal? (code-abi-frame-size abi) 24)
(check-equal? (code-abi-header abi) 24)
(check-equal? (code-abi-params abi) '())
(check-equal? (code-abi-ret abi) '(ret (kind raw) (width 8)))

(printf "tests/core/link-contract: ok\n")
