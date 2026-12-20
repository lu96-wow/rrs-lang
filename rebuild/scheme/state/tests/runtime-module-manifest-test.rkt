#lang racket/base

;; Runtime module manifest regression test:
;;   - the canonical runtime source manifest covers every .rt module under
;;     rt/runtime, scheme/runtime and scheme/state/runtime exactly once;
;;   - every manifest entry exists on disk.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/runtime-path
         "../../compiler/runtime-sources.rkt")

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

(define (rt-files-under dir)
  (append*
   (for/list ([name (in-list (directory-list dir))])
     (define p (build-path dir name))
     (cond
       [(directory-exists? p)
        (if (equal? (path->string name) "compiled") '() (rt-files-under p))]
       [(and (file-exists? p)
             (regexp-match? #rx"[.]rt$" (path->string p)))
        (list (simplify-path p))]
       [else '()]))))

(define expected-dirs
  (list (build-path rebuild-root "rt" "runtime")
        (build-path rebuild-root "scheme" "runtime")
        (build-path rebuild-root "scheme" "state" "runtime")))

(define manifest-paths
  (map simplify-path (runtime-module-paths rebuild-root)))

;; Every listed path exists, appears once, and belongs to a runtime dir.
(for ([p (in-list manifest-paths)])
  (check-true (file-exists? p)
              (format "runtime manifest entry missing: ~a" (path->string p))))

(check-equal? (length manifest-paths)
              (length (remove-duplicates manifest-paths))
              "runtime manifest contains duplicate entries")

(define runtime-files
  (append*
   (for/list ([dir (in-list expected-dirs)])
     (rt-files-under dir))))

(define manifest-set
  (for/hash ([p (in-list manifest-paths)]) (values p #t)))
(define runtime-set
  (for/hash ([p (in-list runtime-files)]) (values p #t)))

;; No runtime .rt file may be omitted from the manifest.
(for ([p (in-list runtime-files)])
  (check-true (hash-has-key? manifest-set p)
              (format "runtime .rt file not in manifest: ~a"
                      (path->string p))))

;; No manifest entry may point outside the runtime source directories.
(for ([p (in-list manifest-paths)])
  (check-true (hash-has-key? runtime-set p)
              (format "manifest entry is not a runtime .rt source: ~a"
                      (path->string p))))

(printf "tests/state/runtime-module-manifest: ok\n")
