#lang racket/base
(require rackunit racket/list "../frontend/api.rkt" "../typecheck/api.rkt" "../liveness/api.rkt" "../regalloc/api.rkt" "../asm-region/api.rkt" "../layout/api.rkt" "../backend/api.rkt" "../lang/rt/api.rkt" "../lang/asm/api.rkt" "../common/api.rkt" "../core/api.rkt" "../types/api.rkt")




;; First vertical slice of the 0019 refactor: the common expander must expand
;; macros without knowing any language's core forms.



(define (expand-src src)
  (define forms (read-syntax-string src))
  (unless (= 1 (length forms)) (error 'test "expected one module"))
  (expand-module (car forms)))

(define (syntax-datums e)
  (map stx->datum (module-expansion-syntax-stream e)))

(define (require-datums e)
  (map stx->datum (module-expansion-requires e)))

(define (provide-datums e)
  (map stx->datum (module-expansion-provides e)))

;; Macro use in an arbitrary language form: the expander does not need to know
;; `foo` or `bar`.
(check-equal?
 (syntax-datums
  (expand-src "(module m rt
                 (define-syntax twice
                   (syntax-rules () ((_ x) (begin x x))))
                 (foo (bar (twice 1)))
                 (provide y))"))
 '((foo (bar (begin 1 1)))))

;; Macro-generated require is discovered during expansion, not by a raw scan.
(check-equal?
 (require-datums
  (expand-src "(module m rt
                 (define-syntax req
                   (syntax-rules () ((_ p) (require p))))
                 (req lib)
                 (provide x))"))
 '((require lib)))

;; Macro-generated provide is collected after expansion.
(check-equal?
 (provide-datums
  (expand-src "(module m rt
                 (define-syntax prov
                   (syntax-rules () ((_ x) (provide x))))
                 (prov y))"))
 '((provide y)))

;; Protocol and macro definition forms do not leak into the syntax stream.
(check-equal?
 (syntax-datums
  (expand-src "(module m rt
                 (define-syntax m (syntax-rules () ((_ x) x)))
                 (require lib)
                 (provide y)
                 (layout-bind uart uart)
                 (bind-rt-entry boot)
                 (define-var (s64 x) 1))"))
 '((define-var (s64 x) 1)))

;; Top-level begin is spliced.
(check-equal?
 (syntax-datums
  (expand-src "(module m rt
                 (begin
                   (define-syntax m (syntax-rules () ((_ x) x)))
                   (define-var (s64 x) (m 1)))
                 (provide x))"))
 '((define-var (s64 x) 1)))

(printf "generic-expand-test: ok\n")
