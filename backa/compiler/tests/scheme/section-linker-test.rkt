#lang racket/base

;; Section-table / independent world-artifact linker test.
;;
;; Compiles a scheme image through the two-world driver and checks that the
;; final image is built from named deterministic sections (boot / scheme-text /
;; rt-text / scheme-data / ... / world-context / stacks / arenas), that code
;; sections are contiguous and every section fits in its declared range.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/list
         racket/file
         racket/path
         "../../common/api.rkt"
         "../../core/api.rkt"
         "../../lang/scheme/api.rkt"
         "../../scheme-driver.rkt"
         "../../link.rkt")

(define source
  "(module m scheme
     (define (main) 42))")

(define c1 (compile-scheme-source source 'm
                                  #:expected (scheme-tag-fixnum 42)))
(define c2 (compile-scheme-source source 'm
                                  #:expected (scheme-tag-fixnum 42)))
(define image (scheme-compilation-image c1))
(define image2 (scheme-compilation-image c2))

(define segs (image-segments image))
(define names (map car segs))

(for ([n (in-list '(boot scheme-text rt-text scheme-data scheme-rodata
                    boundary-rodata
                    scheme-stack-arena scheme-heap-a scheme-heap-b
                    scheme-runtime-state world-context rt-stack rt-arena))])
  (check-true (and (memq n names) #t) (format "missing section ~a" n)))

;; Section rows are (name kind start size bytes); code comes first and code
;; sections stay contiguous under the current relaxation distance model.
(define code-segs (filter (lambda (s) (eq? (cadr s) 'code)) segs))
(define data-segs (filter (lambda (s) (not (eq? (cadr s) 'code))) segs))
(check-true (>= (length code-segs) 3))
(define (seg-start s) (caddr s))
(define (seg-size s) (cadddr s))
(define (seg-end s) (+ (seg-start s) (seg-size s)))
(for ([prev (in-list code-segs)]
      [next (in-list (cdr code-segs))])
  (check-equal? (seg-start next) (seg-end prev)
                "code sections must be contiguous"))
(for ([s (in-list code-segs)])
  (check-equal? (modulo (seg-size s) 4) 0))

;; No two materialized sections overlap, and every section has its declared
;; byte payload.
(define materialized (filter (lambda (s) (bytes? (list-ref s 4))) segs))
(for* ([a (in-list materialized)] [b (in-list materialized)]
       #:unless (eq? a b))
  (define as (seg-start a))
  (define ae (seg-end a))
  (define bs (seg-start b))
  (define be (seg-end b))
  (check-false (and (< as be) (< bs ae))
               (format "overlap ~a ~a" (car a) (car b))))
(for ([s (in-list materialized)])
  (check-equal? (bytes-length (list-ref s 4)) (seg-size s)))

;; Boot is the image entry and lives at the load base; world labels resolve.
(define symbols (image-symbols image))
(define (symbol-address label)
  (define row (assoc label symbols))
  (and row (cadr row)))
(check-equal? (image-entry image) (symbol-address '(scheme-boot)))
(check-equal? (symbol-address '(scheme-boot)) (image-base image))
(check-not-false (symbol-address '(world-context)))
(check-not-false (symbol-address '(scheme-runtime-state)))
(check-not-false (symbol-address '(rt-stack)))
(check-not-false (symbol-address '(rt-arena)))
(check-not-false (symbol-address '(__init)))
(check-not-false (symbol-address '(init-desc)))

;; Section/symbol layout is deterministic across repeated compilations.
(check-equal? (map (lambda (s) (list (car s) (cadr s) (caddr s) (cadddr s)))
                   (image-segments image))
              (map (lambda (s) (list (car s) (cadr s) (caddr s) (cadddr s)))
                   (image-segments image2)))
(check-equal? (image-symbols image) (image-symbols image2))

(printf "tests/scheme/section-linker: ok\n")

;; ---------------------------------------------------------------------------
;; artifact file serialization and standalone linker entry

(define-values (scheme-world rt-world)
  (compile-scheme-source-worlds source 'm
                                #:expected (scheme-tag-fixnum 42)))
(check-true (world-artifact? scheme-world))
(check-true (world-artifact? rt-world))
(check-equal? (world-artifact-world scheme-world) 'scheme)
(check-equal? (world-artifact-world rt-world) 'rt)

(define tmpdir
  (build-path (find-system-path 'temp-dir) "lang-scheme-worlds-test"))
(make-directory* tmpdir)
(define scheme-path (build-path tmpdir "scheme.world"))
(define rt-path (build-path tmpdir "rt.world"))
(write-world-artifact-file scheme-world scheme-path)
(write-world-artifact-file rt-world rt-path)
(check-equal? (read-world-artifact-file scheme-path) scheme-world)
(check-equal? (read-world-artifact-file rt-path) rt-world)

;; Same artifact order as the driver gives a byte-identical image.
(define linked (link-world-files (list scheme-path rt-path)))
(check-equal? (image->bytes linked) (image->bytes image))
;; Boot is always placed first even when the caller passes rt first.
(define linked-reversed (link-world-files (list rt-path scheme-path)))
(check-equal? (map car (take (image-segments linked-reversed) 1)) '(boot))
(check-equal? (image-entry linked-reversed)
              (cadr (assoc '(scheme-boot) (image-symbols linked-reversed))))

(printf "tests/scheme/section-linker serialization: ok\n")
