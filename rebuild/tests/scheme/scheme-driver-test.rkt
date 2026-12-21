#lang racket/base

;; Layer S4 scheme driver end-to-end tests:
;;   - analyze/compile produce rt + scheme worlds and composed image facets;
;;   - image plan completeness and deterministic bytes/views/printing;
;;   - backend + scheme metadata facets;
;;   - boundary manifest validation and negative diagnostics;
;;   - CLI smoke on the warmed process runtime cache.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/port
         racket/string
         (prefix-in ci: "../../core/info/api.rkt")
         (prefix-in ca: "../../core/artifact.rkt")
         (prefix-in cm: "../../core/module.rkt")
         (prefix-in cir: "../../core/ir.rkt")
         (prefix-in sapi: "../../scheme/state/api.rkt")
         "../../driver/scheme.rkt"
         "../../driver/scheme-main.rkt"
         "../../driver/print.rkt"
         "../../driver/session.rkt")

(define src "(module m scheme (define (main) 42) (provide main))")

(define-values (session diags)
  (analyze-scheme-source src 'scheme-driver-test.scm))
(check-equal? (filter ci:diagnostic-error? diags) '())
(define store (session-store session))
(define registry (session-registry session))

(define rt-wid (ci:make-world-id 'rt))
(define scheme-wid (ci:make-world-id 'scheme))
(define image-id (ci:make-image-id 'scheme))

(define (facet e f) (ci:store-get store e f))

;; ---------------------------------------------------------------------------
;; worlds and backend facets

(define rt-sections (facet rt-wid 'world/sections))
(define rt-exports (facet rt-wid 'world/exports))
(define rt-imports (facet rt-wid 'world/imports))
(define rt-artifact (facet rt-wid 'world/artifact))
(check-true (pair? rt-sections))
(check-true (andmap ca:section? rt-sections))
(check-true (pair? rt-exports))
(check-equal? rt-imports '())
(check-true (ca:world-artifact? rt-artifact))
(check-equal? (ca:world-artifact-world rt-artifact) rt-wid)

(define scheme-sections (facet scheme-wid 'world/sections))
(define scheme-exports (facet scheme-wid 'world/exports))
(define scheme-imports (facet scheme-wid 'world/imports))
(define scheme-artifact (facet scheme-wid 'world/artifact))
(check-true (pair? scheme-sections))
(check-true (andmap ca:section? scheme-sections))
(check-true (pair? scheme-exports))
(check-true (ca:world-artifact? scheme-artifact))
(check-equal? (ca:world-artifact-world scheme-artifact) scheme-wid)
(check-equal? (ca:world-artifact-sections scheme-artifact) scheme-sections)
(check-equal? (ca:world-artifact-exports scheme-artifact) scheme-exports)
(check-equal? (ca:world-artifact-imports scheme-artifact) scheme-imports)
(check-equal? (length scheme-imports) (length rt-exports))

(define scheme-section-names (map ca:section-name scheme-sections))
(for ([name '(boot scheme-text scheme-data scheme-rodata boundary-rodata
               world-context rt-stack rt-arena
               scheme-stack-arena scheme-snapshot-arena
               scheme-heap-a scheme-heap-b scheme-runtime-state)])
  (check-true (and (member name scheme-section-names) #t)
              (format "missing scheme section ~a" name)))

(define (export-chain e)
  (cond
    [(ca:code-export? e) (ci:label->chain (ca:code-export-symbol e))]
    [(ca:data-export? e) (ci:label->chain (ca:data-export-symbol e))]
    [(ca:anchor-export? e) (ci:label->chain (ca:anchor-export-symbol e))]
    [else '()]))

(define export-chains (map export-chain scheme-exports))
(define start-label (scheme-compilation-start-label session))
(define start-chain (ci:label->chain start-label))
(check-equal? (ci:label->chain (scheme-compilation-entry session)) '(m main))
(for ([want (list '(scheme-boot) start-chain '(init-desc) '(world-context))])
  (check-true (and (member want export-chains) #t)
              (format "missing scheme export ~s" want)))

(define start-export
  (findf (lambda (e) (and (ca:code-export? e)
                          (equal? (export-chain e) start-chain)))
         scheme-exports))
(check-true (ca:code-export? start-export))
(define start-abi (ca:code-export-abi start-export))
(check-equal? (ca:code-abi-header start-abi) 16)
(check-equal? (ca:code-abi-params start-abi) '())
(check-equal? (ca:code-ret-kind (ca:code-abi-ret start-abi)) 'raw)
(check-equal? (ca:code-ret-width (ca:code-abi-ret start-abi)) 8)

(define module-ids (cm:program-core-index-module-ids
                    (scheme-compilation-core-module session)))
(define final-ids (facet (for/first ([p (in-list (ci:store-list store 'program/core-index))])
                          (car p))
                         'program/final-index))
(check-true (pair? final-ids))
(for ([fid (in-list final-ids)])
  (check-true (ci:store-has? store fid 'function/final))
  (check-true (ci:store-has? store fid 'function/frame))
  (check-true (ci:store-has? store fid 'scheme/live-map))
  (check-true (ci:store-has? store fid 'scheme/code-desc)))
(for ([mid (in-list module-ids)])
  (check-true (ci:store-has? store mid 'module/asm))
  (check-true (ci:store-has? store mid 'module/data))
  (check-true (ci:store-has? store mid 'module/metadata))
  (check-true (ci:store-has? store mid 'scheme/global-roots)))

;; ---------------------------------------------------------------------------
;; image plan / composed image

(define plan (facet image-id 'image/plan))
(define image (facet image-id 'image))
(check-true (ca:image-plan? plan))
(check-equal? (map ci:world-id-name (ca:image-plan-worlds plan))
              '(scheme rt))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-boot plan)))
              '(scheme-boot))
(check-equal? (ca:image-ref-world-id (ca:image-plan-boot plan)) scheme-wid)
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-entry plan)))
              start-chain)
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-init-desc plan)))
              '(init-desc))
(check-equal? (ci:label->chain (ca:image-ref-symbol (ca:image-plan-context plan)))
              '(world-context))

(define order (ca:image-plan-section-order plan))
(define all-keys
  (append (for/list ([s (in-list scheme-sections)])
            (list scheme-wid (ca:section-name s)))
          (for/list ([s (in-list rt-sections)])
            (list rt-wid (ca:section-name s)))))
(check-equal? (length order) (length all-keys))
(check-equal? (length (remove-duplicates order)) (length order))
(define (same-key-set? xs ys)
  (and (= (length xs) (length ys))
       (andmap (lambda (x) (and (member x ys) #t)) xs)))
(check-true (same-key-set? order all-keys))
(check-equal? (car order) (list scheme-wid 'boot))

(check-true (ca:image? image))
(check-true (> (ca:image-base image) 0))
(check-true (> (ca:image-entry image) 0))
(check-true (> (bytes-length (ca:image-bytes image)) 0))
(define img-section-names
  (map ca:image-segment-name (ca:image-segments image)))
(for ([name '(boot scheme-text scheme-data scheme-rodata boundary-rodata
               world-context rt-stack rt-arena
               scheme-stack-arena scheme-snapshot-arena
               scheme-heap-a scheme-heap-b scheme-runtime-state)])
  (check-true (and (member name img-section-names) #t)
              (format "missing image segment ~a" name)))
(define symbols (ca:image-symbols image))
(for ([label (list '(scheme-boot) start-chain '(init-desc)
                   '(world-context) '(scheme-runtime-state)
                   '(scheme-code-map) '(scheme-global-roots))])
  (check-not-false (assoc label symbols)
                   (format "missing image symbol ~s" label)))

;; ---------------------------------------------------------------------------
;; deterministic views / printing

(define (check-view e f)
  (define sexp1 (ci:render-view-datum store e f 'sexp #:registry registry))
  (define sexp2 (ci:render-view-datum store e f 'sexp #:registry registry))
  (define sum1 (ci:render-view-datum store e f 'summary #:registry registry))
  (define sum2 (ci:render-view-datum store e f 'summary #:registry registry))
  (check-equal? sexp1 sexp2 (format "non-deterministic sexp ~a" f))
  (check-equal? sum1 sum2 (format "non-deterministic summary ~a" f))
  (check-equal? (car sexp1) 'view)
  (check-equal? (list-ref sexp1 1) 'sexp)
  (check-equal? (list-ref sum1 1) 'summary))

(define pid (for/first ([p (in-list (ci:store-list store 'program/core-index))])
              (car p)))
(check-view pid 'program/core-index)
(check-view pid 'program/asm)
(check-view pid 'program/data)
(check-view pid 'program/metadata)
(check-view pid 'scheme/program)
(check-view pid 'scheme/boundary-manifest)
(check-view pid 'scheme/runtime-helpers)
(check-view (car final-ids) 'function/final)
(check-view (car final-ids) 'function/frame)
(check-view (car final-ids) 'scheme/live-map)
(check-view (car final-ids) 'scheme/code-desc)
(check-view (car module-ids) 'module/asm)
(check-view (car module-ids) 'module/data)
(check-view (car module-ids) 'module/metadata)
(check-view (car module-ids) 'scheme/global-roots)
(check-view scheme-wid 'scheme/abi-layout)
(check-view rt-wid 'world/artifact)
(check-view scheme-wid 'world/artifact)
(check-view image-id 'image/plan)
(check-view image-id 'image)

(for ([layer '(reader macro backend world image)])
  (define out1 (with-output-to-string
                 (lambda () (print-layer session layer))))
  (define out2 (with-output-to-string
                 (lambda () (print-layer session layer))))
  (check-equal? out1 out2 (format "layer ~a non-deterministic" layer))
  (check-true (> (string-length out1) 0))
  (check-true (regexp-match? #rx"view sexp" out1)))

(define world-out (with-output-to-string
                    (lambda () (print-store session "world/*"))))
(check-true (string-contains? world-out "world/artifact"))
(define scheme-out (with-output-to-string
                     (lambda () (print-store session "scheme/*"))))
(check-true (string-contains? scheme-out "scheme/boundary-manifest"))
(check-true (string-contains? scheme-out "scheme/global-roots"))
(check-true (string-contains? scheme-out "scheme/abi-layout"))

(define spec-datum
  (car (render-print-spec session "image:scheme:image@summary")))
(check-equal? (car spec-datum) 'view)
(check-equal? (list-ref spec-datum 1) 'summary)
(check-true (pair? (render-print-spec
                    session "world:scheme:world/artifact@summary")))
(check-true (pair? (render-print-spec
                    session "world:rt:world/exports@summary")))

;; ---------------------------------------------------------------------------
;; deterministic repeated compile + write-scheme-image!

(define session2 (compile-scheme-source src 'scheme-driver-test.scm))
(define image2 (scheme-compilation-image session2))
(check-equal? (ca:image-bytes image2) (ca:image-bytes image))

(define tmp (make-temporary-file "scheme-driver-test-~a.bin"))
(write-scheme-image! image tmp)
(check-equal? (file->bytes tmp) (ca:image-bytes image))
(delete-file tmp)

;; ---------------------------------------------------------------------------
;; boundary manifest validation diagnostics stop before backend/world build

(define bogus-manifest
  (sapi:scheme-boundary-manifest
   1
   (list (sapi:scheme-boundary-entry '(rt.helper nope) '() 'raw #f '(leaf)))))
(define-values (manifest-session manifest-diags)
  (analyze-scheme-source src 'scheme-driver-test.scm
                         #:rt-manifests (hash 'bogus bogus-manifest)))
(check-true
 (ormap (lambda (d)
          (and (ci:diagnostic-error? d)
               (eq? (ci:diagnostic-code d) 'missing-export)))
        manifest-diags))
(check-false (scheme-compilation-image manifest-session))

;; ---------------------------------------------------------------------------
;; negative source diagnostics: analyze stores, compile raises

(define bad-src
  "(module m scheme (define (main) missing) (provide main))")
(define-values (bad-session bad-diags)
  (analyze-scheme-source bad-src 'bad.scm))
(check-true (pair? bad-diags))
(check-true (ormap (lambda (d)
                     (and (ci:diagnostic-error? d)
                          (string-contains? (ci:diagnostic-message d)
                                            "unbound variable: missing")))
                   bad-diags))
(check-false (scheme-compilation-image bad-session))
(check-exn #rx"unbound variable: missing"
           (lambda () (compile-scheme-source bad-src 'bad.scm)))

;; ---------------------------------------------------------------------------
;; CLI smoke using the warmed runtime cache

(define tmpdir (make-temporary-file "scheme-cli-~a" 'directory))
(define src-path (build-path tmpdir "app.scm"))
(define out-path (build-path tmpdir "out.bin"))
(call-with-output-file src-path #:exists 'replace
  (lambda (out) (display src out)))
(define cli-output
  (with-output-to-string
    (lambda ()
      (define status
        (main (vector (path->string src-path)
                      "-o" (path->string out-path)
                      "--print-layer" "world"
                      "--print-store" "scheme/*"
                      "--print" "image:scheme:image@summary")))
      (check-equal? status 0))))
(check-true (file-exists? out-path))
(check-true (> (file-size out-path) 0))
(check-true (string-contains? cli-output "compiled "))
(check-true (string-contains? cli-output "view summary image"))
(check-true (string-contains? cli-output "world/artifact"))
(delete-directory/files tmpdir)

(printf "tests/scheme/scheme-driver: ok\n")
