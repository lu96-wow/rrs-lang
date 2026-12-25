#lang racket/base

;; Host unit tests for scheme mutation/capture analysis and Core IR lowering
;; (S1 box cells + tail-position marking).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/set
         "../../frontend/reader.rkt"
         "../../../compiler/macro/expand-program.rkt"
         "../../../compiler/macro/model.rkt"
         (only-in "../../lang/scheme/frontend.rkt" parse-scheme-program)
         (prefix-in ast: "../../lang/scheme/ast.rkt")
         "../../backend/scheme/analysis.rkt"
         "../../backend/scheme/lower.rkt"
         "../../backend/scheme/ir.rkt")

(define (parse-src src)
  ;; Unit tests target user-module IR shapes; keep only the surface syntax
  ;; default module (do not pull in the control runtime module).
  (define mp (expand-program
              (read-program-string
               src '<scheme-analysis-test>
               #:default-paths (list (first default-module-file-paths)))))
  (parse-scheme-program (macro-program-modules mp) #f))

(define (all-ir-exprs e)
  (let loop ([e e] [acc '()])
    (define own (cons e acc))
    (cond
      [(sc-if? e)
       (loop (sc-if-alt e) (loop (sc-if-then e) (loop (sc-if-test e) own)))]
      [(sc-begin? e)
       (for/fold ([acc own]) ([x (in-vector (sc-begin-exprs e))]) (loop x acc))]
      [(sc-prim? e)
       (for/fold ([acc own]) ([x (in-vector (sc-prim-args e))]) (loop x acc))]
      [(sc-app? e)
       (loop (sc-app-callee e)
             (for/fold ([acc own]) ([x (in-vector (sc-app-args e))]) (loop x acc)))]
      [(sc-tail-app? e)
       (loop (sc-tail-app-callee e)
             (for/fold ([acc own]) ([x (in-vector (sc-tail-app-args e))]) (loop x acc)))]
      [(sc-global-set!? e) (loop (sc-global-set!-value e) own)]
      [(sc-set-local!? e) (loop (sc-set-local!-value e) own)]
      [(sc-box-alloc? e) (loop (sc-box-alloc-init e) own)]
      [(sc-box-ref? e) (loop (sc-box-ref-box e) own)]
      [(sc-box-set!? e) (loop (sc-box-set!-value e) (loop (sc-box-set!-box e) own))]
      [else own])))

(define (lowered-exprs src)
  (define core (lower-scheme-program (parse-src src)))
  (append* (for/list ([f (in-vector (sc-core-program-functions core))])
             (all-ir-exprs (sc-core-function-body f)))))

(define (has-node? src pred)
  (for/or ([e (in-list (lowered-exprs src))]) (pred e)))

;; captured + assigned -> box
(define letrec-src
  "(module (app) scheme
     (define (main)
       (letrec ((f (lambda (n) (if (= n 0) 1 (f (- n 1))))))
         (f 5)))
     (provide main))")
(check-true (has-node? letrec-src sc-box-alloc?))
(check-true (has-node? letrec-src sc-box-ref?))
(check-true (has-node? letrec-src sc-box-set!?))
;; lowering replaces the dynamic app to f with a tail call inside the if branch
(check-true (has-node? letrec-src sc-tail-app?))

;; captured but not assigned -> no box
(check-false
 (has-node? "(module (app) scheme
               (define (main) (let ((x 1)) ((lambda () x))))
               (provide main))"
            sc-box-alloc?))

;; assigned but not captured -> plain local set!, no box
(define local-set-src
  "(module (app) scheme
     (define (main) (let ((x 1)) (begin (set! x 42) x)))
     (provide main))")
(check-true (has-node? local-set-src sc-set-local!?))
(check-false (has-node? local-set-src sc-box-alloc?))

;; tail-position marking: function body / if branches / begin last are tail
(define tail-src
  "(module (app) scheme
     (define (f x) (g x))
     (define (h x) (if x (g x) (i x)))
     (define (k x) (begin (g x) (g x)))
     (define (g x) x)
     (define (i x) x)
     (define (main) 42)
     (provide f h k g i main))")
(define core (lower-scheme-program (parse-src tail-src)))
(define fn-map
  (for/hash ([f (in-vector (sc-core-program-functions core))])
    (values (sc-core-function-id f) f)))
(define (body-of id) (sc-core-function-body (hash-ref fn-map id)))
(check-true (sc-tail-app? (body-of 'sc_fn_0)))
(check-true (sc-if? (body-of 'sc_fn_1)))
(check-true (sc-tail-app? (sc-if-then (body-of 'sc_fn_1))))
(check-true (sc-tail-app? (sc-if-alt (body-of 'sc_fn_1))))
(define kbody (body-of 'sc_fn_2))
(check-true (sc-begin? kbody))
(check-true (sc-app? (vector-ref (sc-begin-exprs kbody) 0)))
(check-true (sc-tail-app? (vector-ref (sc-begin-exprs kbody) 1)))

;; analysis classification directly on parsed AST
(define ast-prog (parse-src letrec-src))
(define a (analyze-scheme-program ast-prog))
(define all-params
  (for*/list ([f (in-vector (ast:sc-program-functions ast-prog))]
              [bid (in-vector (ast:sc-function-param-ids f))])
    bid))
(define boxed-params
  (filter (lambda (bid) (sc-analysis-binding-boxed? a bid)) all-params))
(check-true (>= (length boxed-params) 1))
(for ([bid (in-list boxed-params)])
  (check-true (sc-analysis-binding-assigned? a bid))
  (check-true (sc-analysis-binding-captured? a bid)))

;; lowering is deterministic
(define p1 (sc-core-program->datum (lower-scheme-program (parse-src letrec-src))))
(define p2 (sc-core-program->datum (lower-scheme-program (parse-src letrec-src))))
(check-equal? p1 p2)

(printf "tests/backend/scheme-analysis: ok\n")
