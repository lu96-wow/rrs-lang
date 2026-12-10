#lang racket/base

;; 模块图（12 §2.1）
;;
;; 输入是读进来的 module 形式（datum）。输出是拓扑序的运行期 module，
;; 以及恰好一个 image-map module（可以没有，单模块切片仍然可用）。
;;
;; v1 支持：`(require <path>)`、`(provide id | (value id) | (all-defined-out) | (rename-out …))`。

(provide (struct-out module-graph)
         build-graph
         module-form-path
         module-form-lang
         module-form-body
         require-paths)

(require racket/list
         racket/match
         "../common/api.rkt"
         "require-spec.rkt"
         "scan.rkt")

(struct module-graph (image-map modules order) #:transparent)
;; image-map : module 形式或 #f
;; modules   : hash path -> module 形式
;; order     : 运行期 module 的 path（拓扑序，同层按源码序）

(define (require-paths form)
  (append* (for/list ([spec (in-list (module-scan-requires (scan-module form)))])
             (require-spec-paths spec))))

(define (build-graph forms)
  (define maps '())
  (define runtime-rev '())
  (for ([form (in-list forms)])
    (case (module-form-lang form)
      [(image-map) (set! maps (cons form maps))]
      [(rt scheme) (set! runtime-rev (cons form runtime-rev))]
      [else (error 'modules "unknown module lang: ~a" (module-form-lang form))]))
  (when (> (length maps) 1)
    (error 'modules "exactly one image-map module is allowed"))
  (define runtime (reverse runtime-rev))
  (define by-path (make-hash))
  (define deps (make-hash))
  (for ([form (in-list runtime)])
    (define p (module-form-path form))
    (when (hash-has-key? by-path p)
      (error 'modules "duplicate module path: ~a" p))
    (hash-set! by-path p form)
    (define scan (scan-module form))
    (hash-set! deps p
               (append* (for/list ([spec (in-list (module-scan-requires scan))])
                          (require-spec-paths spec)))))
  ;; 未知依赖
  (for ([form (in-list runtime)])
    (for ([dep (in-list (hash-ref deps (module-form-path form)))])
      (unless (hash-has-key? by-path dep)
        (error 'modules "module ~a requires unknown module ~a" (module-form-path form) dep))))
  ;; 拓扑序：DFS，同层按源码序（12 MO5）
  (define order-rev '())
  (define done (make-hash))
  (define stack '())
  (define (visit p)
    (cond
      [(hash-ref done p #f) (void)]
      [(memq p stack) (error 'modules "require cycle: ~a" (reverse (cons p stack)))]
      [else
       (set! stack (cons p stack))
       (for ([dep (in-list (hash-ref deps p))]) (visit dep))
       (set! stack (cdr stack))
       (hash-set! done p #t)
       (set! order-rev (cons p order-rev))]))
  (for ([form (in-list runtime)]) (visit (module-form-path form)))
  (module-graph (and (pair? maps) (car maps)) by-path (reverse order-rev)))
