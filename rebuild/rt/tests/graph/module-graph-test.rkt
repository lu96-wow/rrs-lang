#lang racket/base

;; tests/graph/module-graph-test.rkt — one shared module graph, independent projections.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         "../../compiler/common/api.rkt"
         "../../compiler/common/module-spec.rkt"
         "../../compiler/common/module-graph.rkt"
         "../../compiler/macro/module-graph-view.rkt"
         "../../compiler/macro/graph.rkt")

(define g0 empty-module-graph)
(define g1 (module-graph-add-node g0 'app 'rt))
(define g2 (module-graph-add-node g1 'lib 'rt))
(define g3 (module-graph-add-node g2 'util 'rt))

(define req-macro-form (datum->syntax #f '(require lib)))
(define req-value-form (datum->syntax #f '(require (only-in util (value x)))))
(define req-bare-form (datum->syntax #f '(require util)))

;; `except-in` imports every non-excluded name, so an explicit value selector
;; cannot prove that no macro is imported.
(check-true
 (require-spec-may-import-macro?
  (parse-require-spec '(except-in util (value x)))))
(check-false
 (require-spec-may-import-macro?
  (parse-require-spec '(only-in util (value x)))))
(check-equal?
 (map car (require-spec-items (parse-require-spec '(for-syntax util))))
 '(syntax))
(check-equal?
 (map car
      (require-spec-items
       (parse-require-spec '(for-phase meta-syntax util))))
 '(meta-syntax))

(define g4 (module-graph-add-require-form g3 'app req-macro-form))
(define g5 (module-graph-add-require-form g4 'app req-value-form))

(define g6
  (module-graph-add-require-edge
   g5 'app 'lib req-macro-form (parse-require-spec 'lib) phase-runtime 'source #f 0))

(define g7
  (module-graph-add-require-edge
   g6 'app 'util req-value-form
   (parse-require-spec '(only-in util (value x))) phase-runtime 'source #f 1))

(define g8
  (module-graph-add-require-edge
   g7 'app 'util req-bare-form (parse-require-spec 'util) phase-runtime 'source #f 2))

(define g9 (module-graph-add-provide-form g8 'app (datum->syntax #f '(provide y))))

;; The full graph keeps value-only and macro-relevant edges.
(check-equal?
 (map require-edge->datum (module-graph-require-edges g9))
 '((require-edge app lib (require lib) lib runtime source #f 0)
   (require-edge app util
                 (require (only-in util (value x)))
                 (only-in util (value x)) runtime source #f 1)
   (require-edge app util (require util) util runtime source #f 2)))

;; Macro projection is exact from spec syntax, and does not mutate the full graph.
(check-equal?
 (map macro-edge->datum
      (macro-graph-edges (module-graph->macro-graph g9)))
 '((macro-edge app lib runtime 0)
   (macro-edge app util runtime 2)))

(check-equal?
 (map require-edge->datum (module-graph-require-edges g9))
 '((require-edge app lib (require lib) lib runtime source #f 0)
   (require-edge app util
                 (require (only-in util (value x)))
                 (only-in util (value x)) runtime source #f 1)
   (require-edge app util (require util) util runtime source #f 2)))

;; Query helpers: node lookup, edge direction, phase filter, dependency/provider.
(check-true (module-graph-has-node? g9 'app))
(check-false (module-graph-has-node? g9 'missing))
(check-equal? (module-graph-dependencies g9 'app) '(lib util))
(check-equal? (module-graph-providers g9 'util) '(app))
(check-equal? (length (module-graph-require-edges/from g9 'app)) 3)
(check-equal? (length (module-graph-require-edges/to g9 'util)) 2)
(check-equal? (length (module-graph-require-edges/phase g9 phase-runtime)) 3)

(check-equal? (module-graph-order g9) '(lib util app))
(check-equal? (module-graph-order g9 #:edge-filter (lambda (e) #f))
              '(app lib util))

(define cycle-g
  (let* ([g (module-graph-add-node
             (module-graph-add-node empty-module-graph 'a 'rt)
             'b 'rt)]
         [e1 (datum->syntax #f '(require b))]
         [e2 (datum->syntax #f '(require a))]
         [g (module-graph-add-require-edge
             g 'a 'b e1 (parse-require-spec 'b) phase-runtime 'source #f 0)]
         [g (module-graph-add-require-edge
             g 'b 'a e2 (parse-require-spec 'a) phase-runtime 'source #f 1)])
    g))
(check-exn exn:fail? (lambda () (module-graph-order cycle-g)))

;; Edges must connect known nodes.
(check-exn exn:fail?
           (lambda ()
             (module-graph-add-require-edge
              g1 'app 'missing (datum->syntax #f '(require missing))
              (parse-require-spec 'missing) phase-runtime 'source #f 0)))

(define mg9 (module-graph->macro-graph g9))
(check-equal? (macro-graph-dependencies mg9 'app) '(lib util))
(check-equal? (macro-graph-providers mg9 'util) '(app))
(check-equal? (length (macro-graph-edges/from mg9 'app)) 2)
(check-equal? (length (macro-graph-edges/phase mg9 phase-runtime)) 2)
(check-equal? (macro-graph-order mg9 '(app lib util)) '(lib util app))

(define macro-cycle
  (make-macro-graph
   (list (make-macro-edge 'a 'b phase-runtime 0)
         (make-macro-edge 'b 'a phase-runtime 1))))
(check-exn #rx"macro dependency cycle: \\(a b a\\)"
           (lambda () (macro-graph-order macro-cycle '(a b))))

;; provide is node data, not an edge.
(check-equal?
 (module-node->datum (module-graph-node g9 'app))
 '(module-node app rt
               ((require lib) (require (only-in util (value x))))
               ((provide y))))

(printf "tests/graph/module-graph: ok\n")
