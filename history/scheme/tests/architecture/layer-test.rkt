#lang racket/base

;; Layer dependency regression test:
;;   - rt/** must not require anything under scheme/**;
;;   - scheme/state/compiler/** must not require anything under
;;     scheme/compiler/** (no reverse dependency / cycle).

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         racket/path
         racket/runtime-path)

(define-runtime-path here ".")
(define rebuild-root (simplify-path (build-path here 'up 'up 'up)))

(define (rkt-files root)
  (append*
   (for/list ([name (in-list (directory-list root))])
     (define p (build-path root name))
     (cond
       [(directory-exists? p)
        (if (equal? (path->string name) "compiled") '() (rkt-files p))]
       [(and (file-exists? p)
             (regexp-match? #rx"[.]rkt$" (path->string p)))
        (list p)]
       [else '()]))))

(define (starts-with? s prefix)
  (and (>= (string-length s) (string-length prefix))
       (equal? (substring s 0 (string-length prefix)) prefix)))

(define (path-under? p root)
  (define a (path->string (simplify-path p)))
  (define r (path->string (simplify-path root)))
  (define prefix (if (regexp-match? #rx"/$" r) r (string-append r "/")))
  (starts-with? a prefix))

(define required-rkt-pattern #px"\"([^\"]+\\.rkt)\"")

(define (require-paths file)
  (for/list ([m (in-list (regexp-match* required-rkt-pattern
                                        (file->string file)
                                        #:match-select values))])
    (simplify-path (build-path (path-only file) (cadr m)))))

(define (check-no-cross label files forbidden-root)
  (for ([f (in-list files)])
    (for ([dep (in-list (require-paths f))])
      (check-false (path-under? dep forbidden-root)
                   (format "~a: ~a requires forbidden layer module ~a"
                           label (path->string f) (path->string dep))))))

(check-no-cross "rt" (rkt-files (build-path rebuild-root "rt"))
                (build-path rebuild-root "scheme"))
(check-no-cross "scheme/state/compiler"
                (rkt-files (build-path rebuild-root "scheme" "state" "compiler"))
                (build-path rebuild-root "scheme" "compiler"))

(printf "tests/architecture/layer: ok\n")
