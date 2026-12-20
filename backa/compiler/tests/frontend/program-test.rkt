#lang racket/base

;; Unified frontend program graph: mixed module languages, per-language
;; analyses, and entry selection (scheme or rt).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/port
         "../../common/api.rkt"
         "../../macro/api.rkt"
         "../../core/api.rkt"
         (prefix-in rt-reader: "../../lang/rt/reader.rkt")
         (prefix-in scheme-reader: "../../lang/scheme/reader.rkt")
         (prefix-in frontend-reader: "../../frontend/reader.rkt")
         "../../frontend/program.rkt")

(define (expand-modules modules #:scope-world [sw #f])
  (define scope-world (or sw (make-scope-world)))
  (values (expand-program modules #:scope-world scope-world)
          scope-world))

(define (module-labels core)
  (for/list ([f (in-list (core-module-funs core))])
    (core-fun-label f)))

;; ---------------------------------------------------------------------------
;; mixed program with scheme entry: graph keeps both language worlds and picks
;; the scheme entry label.

(define mixed-source
  "(module rt-helper rt
     (define (plus1 (s64 x)) s64 (return (+ x 1)))
     (provide plus1))
   (module app scheme
     (require rt-helper)
     (define (main) 42))")

(define mixed-modules
  (frontend-reader:read-program-string mixed-source 'mixed #:module-path '(mixed app.scm)))
(define-values (mixed-program mixed-scope)
  (expand-modules mixed-modules))
(define-values (mixed-graph mixed-diags)
  (analyze-frontend-program mixed-program
                            (entry-module 'app)
                            #:scope-world mixed-scope))
(check-equal? mixed-diags '())
(check-true (frontend-program? mixed-graph))
(check-equal? (frontend-program-entry-path mixed-graph) 'app)
(check-equal? (frontend-program-entry-language mixed-graph) 'scheme)
(check-equal? (frontend-program-entry-label mixed-graph) '(app main))
(check-true (frontend-program-rt-present? mixed-graph))
(check-true (frontend-program-scheme-present? mixed-graph))
(check-not-false (member '(rt-helper plus1)
                         (module-labels (frontend-program-rt-core mixed-graph))))
(check-not-false (member '(app main)
                         (module-labels (frontend-program-scheme-core mixed-graph))))

(define nodes (frontend-program-modules mixed-graph))
(define rt-node
  (findf (lambda (n) (equal? (frontend-module-path n) 'rt-helper)) nodes))
(define app-node
  (findf (lambda (n) (equal? (frontend-module-path n) 'app)) nodes))
(check-not-false rt-node)
(check-not-false app-node)
(check-equal? (frontend-module-language rt-node) 'rt)
(check-equal? (frontend-module-role rt-node) 'runtime)
(check-true (frontend-module-runtime? rt-node))
(check-equal? (frontend-module-language app-node) 'scheme)
(check-true (frontend-module-entry? app-node))
(define app-deps (frontend-module-dependencies app-node))
(define boundary-deps
  (filter (lambda (d) (eq? (frontend-dep-kind d) 'boundary)) app-deps))
(check-equal? (map frontend-dep-path boundary-deps) '(rt-helper))

;; The graph is printable s-exp data (no syntax/scope leaves).
(define printed (with-output-to-string (lambda () (write mixed-graph))))
(check-true (> (string-length printed) 0))
(define reparsed (read (open-input-string printed)))
(check-true (frontend-program? reparsed))

;; ---------------------------------------------------------------------------
;; rt entry program: same graph shape, entry language/label from rt frontend.

(define rt-source
  "(module rt-main rt
     (define (main) s64 (return 42))
     (provide main))")
(define rt-modules
  (rt-reader:read-program-string rt-source 'rt-main #:module-path '(rt-main)))
(define-values (rt-program rt-scope)
  (expand-modules rt-modules))
(define-values (rt-graph rt-diags)
  (analyze-frontend-program rt-program
                            (entry-module 'rt-main)
                            #:scope-world rt-scope))
(check-equal? rt-diags '())
(check-equal? (frontend-program-entry-path rt-graph) 'rt-main)
(check-equal? (frontend-program-entry-language rt-graph) 'rt)
(check-equal? (frontend-program-entry-label rt-graph) '(rt-main main))
(check-not-false (frontend-program-rt-entry-key rt-graph))
(check-true (frontend-program-rt-present? rt-graph))
(check-false (frontend-program-scheme-present? rt-graph))
(check-not-false (member '(rt-main main)
                         (module-labels (frontend-program-rt-core rt-graph))))

;; ---------------------------------------------------------------------------
;; missing entry function is a frontend diagnostic, not an exception.

(define no-entry-source
  "(module app scheme (provide x) (define x 1))")
(define no-entry-modules
  (scheme-reader:read-program-string no-entry-source 'no-entry #:module-path '(no-entry)))
(define-values (no-entry-program no-entry-scope)
  (expand-modules no-entry-modules))
(define-values (no-entry-graph no-entry-diags)
  (analyze-frontend-program no-entry-program
                            (entry-module 'app)
                            #:scope-world no-entry-scope))
(check-false no-entry-graph)
(check-true (pair? no-entry-diags))

;; ---------------------------------------------------------------------------
;; rt -> scheme cross-world require is rejected by the frontend graph.

(define bad-source
  "(module s scheme (define x 1) (provide x))
   (module r rt
     (require s)
     (define (main) s64 (return 1))
     (provide main))")
(define bad-modules
  (frontend-reader:read-program-string bad-source 'bad #:module-path '(bad bad.scm)))
(define-values (bad-program bad-scope)
  (expand-modules bad-modules))
(define-values (bad-graph bad-diags)
  (analyze-frontend-program bad-program
                            (entry-module 'r)
                            #:scope-world bad-scope))
(check-false bad-graph)
(check-true
 (ormap (lambda (d)
          (regexp-match? #rx"cross-world require only supports scheme -> rt"
                         (diagnostic-msg d)))
        bad-diags))

(printf "tests/frontend/program: ok\n")
