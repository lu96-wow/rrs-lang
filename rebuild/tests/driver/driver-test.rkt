#lang racket/base

;; Layer 4 driver tests: end-to-end image, world/image facets, printing, API.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         racket/runtime-path
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         "../../driver/driver.rkt"
         "../../driver/api.rkt"
         "../../driver/print.rkt"
         "../../driver/session.rkt"
         (prefix-in wi: "../../link/world-image.rkt"))

(define-runtime-path here ".")

(define src
  #<<EOF
(module m rt
  (define (s64 g) (+ 1 2))
  (define (main) s64 (return (add g 3)))
  (define (add (s64 x) (s64 y)) s64 (return (+ x y)))
  (provide g add main))
EOF
  )

(define (export-symbol-chain e)
  (cond
    [(ca:code-export? e) (ci:label->chain (ca:code-export-symbol e))]
    [(ca:data-export? e) (ci:label->chain (ca:data-export-symbol e))]
    [(ca:anchor-export? e) (ci:label->chain (ca:anchor-export-symbol e))]
    [else '()]))

(define session (compile-rt-source src 'driver-test.rt))
(define store (session-store session))
(define registry (session-registry session))
(check-true (compilation? session))

;; api helpers
(define img (compilation-image session))
(define core (compilation-core-module session))
(define asm (compilation-asm session))
(define finals (compilation-final-module session))
(check-true (ca:image? img))
(check-true (> (bytes-length (ca:image-bytes img)) 0))
(check-true (cm:program-core-index? core))
(check-true (ca:asm-program? asm))
(check-true (pair? finals))
(check-true (andmap cir:core-function? finals))
(check-equal? (compilation-module-path session) 'm)
(check-true (string? (compilation-source session)))
(check-true (string-contains? (compilation-source session) "(module m rt"))

;; world/image store facets
(define wid (world-id-of-session session))
(define iid (image-id-of-session session))
(check-true (ci:world-id? wid))
(check-true (ci:image-id? iid))
(define sections (ci:store-get store wid 'world/sections))
(define exports (ci:store-get store wid 'world/exports))
(define imports (ci:store-get store wid 'world/imports))
(define layout (ci:store-get store wid 'world/abi-layout))
(define artifact (ci:store-get store wid 'world/artifact))
(define plan (ci:store-get store iid 'image/plan))
(define image (ci:store-get store iid 'image))

(check-true (pair? sections))
(check-true (andmap ca:section? sections))
(check-true (pair? exports))
(check-equal? imports '())
(check-true (wi:abi-layout? layout))
(check-true (ca:world-artifact? artifact))
(check-equal? (ca:world-artifact-world artifact) wid)
(check-equal? (ca:world-artifact-sections artifact) sections)
(check-equal? (ca:world-artifact-exports artifact) exports)
(check-equal? (ca:world-artifact-imports artifact) imports)
(check-equal? (ca:world-artifact-link-abi artifact) 1)
(check-equal? (wi:abi-layout-context-size layout) 208)
(check-equal? (wi:abi-layout-init-desc-size layout) 176)

(define section-names (map ca:section-name sections))
(for ([name '(boot rt-text rt-data rt-rodata boundary-rodata
               world-context rt-stack rt-arena)])
  (check-true (and (member name section-names) #t)
              (format "missing section ~a" name)))

(define export-chains (map export-symbol-chain exports))
(for ([want '((m main) (m add) (m g) (boot) (#%image-init)
              (init-desc) (world-context))])
  (check-true (and (member want export-chains) #t)
              (format "missing export ~s" want)))
(define main-export
  (findf (lambda (e)
           (and (ca:code-export? e)
                (equal? (ci:label->chain (ca:code-export-symbol e))
                        '(m main))))
         exports))
(check-true (ca:code-export? main-export))
(check-equal? (ca:code-abi-header (ca:code-export-abi main-export)) 24)
(check-equal? (ca:code-ret-kind
               (ca:code-abi-ret (ca:code-export-abi main-export)))
              'raw)
(check-equal? (ca:code-ret-width
               (ca:code-abi-ret (ca:code-export-abi main-export)))
              8)

(check-true (ca:image-plan? plan))
(check-equal? (ca:image-plan-link-abi plan) 1)
(check-equal? (ca:image-plan-worlds plan) (list wid))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-boot plan)))
              '(boot))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-entry plan)))
              '(#%image-init))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-init-desc plan)))
              '(init-desc))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-context plan)))
              '(world-context))
(check-equal? (map cadr (ca:image-plan-section-order plan)) section-names)
(check-true (andmap (lambda (entry) (equal? (car entry) wid))
                    (ca:image-plan-section-order plan)))

(check-true (ca:image? image))
(check-true (> (ca:image-base image) 0))
(check-true (> (ca:image-entry image) 0))
(check-true (> (bytes-length (ca:image-bytes image)) 0))
(define img-sections (map ca:image-segment-name (ca:image-segments image)))
(for ([name '(boot rt-text rt-data rt-rodata boundary-rodata
               world-context rt-stack rt-arena)])
  (check-true (and (member name img-sections) #t)))
(define symbols (ca:image-symbols image))
(for ([label '((boot) (#%image-init) (m main) (__init)
               (init-desc) (world-context))])
  (check-not-false (assoc label symbols)
                   (format "missing image symbol ~s" label)))
(check-equal? (ca:image-entry image)
              (cadr (assoc '(boot) symbols)))

;; deterministic views for all world/image facets
(for ([pair (in-list (list (cons wid 'world/sections)
                           (cons wid 'world/exports)
                           (cons wid 'world/imports)
                           (cons wid 'world/abi-layout)
                           (cons wid 'world/artifact)
                           (cons iid 'image/plan)
                           (cons iid 'image)))])
  (define e (car pair))
  (define facet (cdr pair))
  (define sexp1 (ci:render-view-datum store e facet 'sexp #:registry registry))
  (define sexp2 (ci:render-view-datum store e facet 'sexp #:registry registry))
  (define sum1 (ci:render-view-datum store e facet 'summary #:registry registry))
  (define sum2 (ci:render-view-datum store e facet 'summary #:registry registry))
  (check-equal? sexp1 sexp2)
  (check-equal? sum1 sum2)
  (check-equal? (car sexp1) 'view)
  (check-equal? (list-ref sexp1 1) 'sexp))

;; image sexp view must not inline full image bytes
(define image-view (ci:render-view-datum store iid 'image 'sexp #:registry registry))
(check-true (regexp-match? #rx"byte-count" (format "~s" image-view)))
(check-true (< (string-length (format "~s" image-view)) 200000))

;; print-layer each layer deterministically
(for ([layer (in-list (layer-names))])
  (define out1
    (with-output-to-string (lambda () (print-layer session layer))))
  (define out2
    (with-output-to-string (lambda () (print-layer session layer))))
  (check-equal? out1 out2 (format "layer ~a printing not deterministic" layer))
  (check-true (> (string-length out1) 0) (format "layer ~a printed nothing" layer))
  (check-true (regexp-match? #rx"view sexp" out1)))
(define world-out
  (with-output-to-string (lambda () (print-layer session 'world))))
(check-true (string-contains? world-out "world/artifact"))
(define image-out
  (with-output-to-string (lambda () (print-layer session 'image))))
(check-true (string-contains? image-out "image/plan"))

;; print-store patterns and views
(define store-world-out
  (with-output-to-string (lambda () (print-store session "world/*"))))
(check-true (string-contains? store-world-out "world/artifact"))
(check-true (string-contains? store-world-out "world/sections"))
(define store-summary-out
  (with-output-to-string (lambda () (print-store session "image" #:view 'summary))))
(check-true (string-contains? store-summary-out "view summary image"))

;; --print entity specs
(define spec-datum (car (render-print-spec session "image:rt:image@summary")))
(check-equal? (car spec-datum) 'view)
(check-equal? (list-ref spec-datum 1) 'summary)
(check-true (pair? (render-print-spec session "module:m:module/header@sexp")))
(check-true (pair? (render-print-spec session "world:rt:world/artifact@summary")))
(define print-spec-out
  (with-output-to-string
    (lambda () (print-print-spec session "world:rt:world/imports@sexp"))))
(check-true (string-contains? print-spec-out "world/imports"))

;; determinism across two sessions
(define session2 (compile-rt-source src 'driver-test.rt))
(check-equal? (ca:image-bytes (compilation-image session2))
              (ca:image-bytes img))
(check-equal? (render-layer session 'image)
              (render-layer session2 'image))

;; negative diagnostic: analyze returns diagnostics, compile raises
(define bad-src
  "(module m rt (define (main) s64 (return missing)) (provide main))")
(define-values (bad-session bad-diags)
  (analyze-rt-source bad-src 'bad.rt))
(check-false (program-id-of-session bad-session))
(check-true (pair? bad-diags))
(check-true (ormap ci:diagnostic-error? bad-diags))
(check-exn #rx"unbound variable: missing"
           (lambda () (compile-rt-source bad-src 'bad.rt)))

;; file-based compile with require dependency fixture
(define fixture-dir (build-path here ".." "fixtures" "driver"))
(define app-path (simplify-path (build-path fixture-dir "app.rt") #f))
(define lib-path (simplify-path (build-path fixture-dir "lib.rt") #f))
(define-values (fsession fdiags) (analyze-rt-file app-path))
(check-equal? (filter ci:diagnostic-error? fdiags) '())
(define fimg (compilation-image fsession))
(check-true (ca:image? fimg))
(check-true (> (bytes-length (ca:image-bytes fimg)) 0))
(define fsession2 (compile-rt-file app-path))
(define fcore (compilation-core-module fsession2))
(check-true (cm:program-core-index? fcore))
(check-equal? (length (cm:program-core-index-module-ids fcore)) 2)
(check-true (>= (length (cm:program-core-index-function-ids fcore)) 3))
(define fwid (world-id-of-session fsession2))
(define fart (ci:store-get (session-store fsession2) fwid 'world/artifact))
(define fexport-lasts
  (map (lambda (chain) (and (pair? chain) (last chain)))
       (map export-symbol-chain (ca:world-artifact-exports fart))))
(check-true (and (member 'main fexport-lasts) #t))
(check-true (and (member 'inc fexport-lasts) #t))
(check-true (and (member 'base fexport-lasts) #t))

;; build on a session with missing facets records diagnostics instead of throwing
(define empty-session (make-compile-session))
(wi:register-world-image-facets! empty-session)
(define-values (ewid eiid)
  (wi:build-rt-world-image! empty-session #f))
(check-true (ci:world-id? ewid))
(check-true (ci:image-id? eiid))
(check-true (pair? (session-diagnostics empty-session)))

(printf "tests/driver/driver: ok\n")
