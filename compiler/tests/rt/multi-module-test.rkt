#lang racket/base

;; Multi-module value/type import projection + driver integration.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         "../../common/api.rkt"
         "../../common/diagnostic.rkt"
         "../../core/api.rkt"
         "../../lang/rt/api.rkt"
         "../../macro/api.rkt"
         "../../driver.rkt")

(define (find-field x key) (cadr (assq key (cdr x))))

;; ---------------------------------------------------------------------------
;; value/type imports + struct layout + global/function labels across modules

(define multi-src
  #<<EOF
(module app rt
  (require (rename-in lib [add plus] [(value base) origin] [Point P]))
  (define-fun (main ()) s64
    (let (((P p) (make P (x 3) (y 2))))
      (return (plus origin (field-ref p x)))))
  (provide main))
(module lib rt
  (struct Point ((x s64) (y s64)))
  (define-var (s64 base) 10)
  (define-fun (add ((s64 a) (s64 b))) s64
    (return (+ a b)))
  (provide Point base add))
EOF
  )

(define c (compile-rt-source multi-src 'multi.rt))
(check-true (compilation? c))
(check-equal? (compilation-module-path c) 'app)
(check-equal? (entry-function-label (compilation-entry-function c)) '(app main))
(define core (compilation-core-module c))
(check-equal? (verify-core core) '())
(check-equal? (map core-fun-label (core-module-funs core))
              '((app main) #%image-init (lib add)))
(check-equal? (map core-global-label (core-module-globals core))
              '((lib base)))
(check-not-false (assoc '(app main) (image-symbols (compilation-image c))))
(check-not-false (assoc '(lib add) (image-symbols (compilation-image c))))

;; ---------------------------------------------------------------------------
;; rename-in / re-export / all-from-out

(define reexport-src
  #<<EOF
(module app rt
  (require (rename-in mid [add2 plus] [Point Point]))
  (define-fun (main ()) s64
    (let (((Point p) (make Point (x 2) (y 3))))
      (return (plus (field-ref p y) 1))))
  (provide main))
(module mid rt
  (require (rename-in lib [add plus] [Point Point]))
  (provide (rename-out [plus add2]) Point))
(module lib rt
  (struct Point ((x s64) (y s64)))
  (define-fun (add ((s64 a) (s64 b))) s64 (return (+ a b)))
  (provide Point add))
EOF
  )
(define c2 (compile-rt-source reexport-src 'reexport.rt))
(check-equal? (verify-core (compilation-core-module c2)) '())
(check-equal? (map core-fun-label (core-module-funs (compilation-core-module c2)))
              '((app main) #%image-init (lib add)))

(define all-from-src
  #<<EOF
(module app rt
  (require mid)
  (define-fun (main ()) s64 (return (inc 1)))
  (provide main))
(module mid rt
  (require lib)
  (provide (all-from-out lib)))
(module lib rt
  (define-fun (inc ((s64 x))) s64 (return (+ x 1)))
  (provide inc))
EOF
  )
(define c3 (compile-rt-source all-from-src 'all-from.rt))
(check-equal? (verify-core (compilation-core-module c3)) '())

;; ---------------------------------------------------------------------------
;; file loading: root requires dependency file, entry is the root file

(define root (make-temporary-file "rt-multi-~a" 'directory))
(define lib-path (build-path root "lib.rt"))
(define app-path (build-path root "app.rt"))
(define (write-source path text)
  (call-with-output-file path #:exists 'replace
    (lambda (out) (display text out))))

(write-source lib-path
 "rt
(define-var (s64 base) 5)
(define-fun (inc ((s64 x))) s64 (return (+ x base)))
(provide base inc)\n")
(write-source app-path
 "rt
(require \"lib.rt\")
(define-fun (main ()) s64 (return (inc 1)))
(provide main)\n")
(define fc (compile-rt-file app-path))
(check-true (compilation? fc))
(define app-mp
  (file-path->module-path
   (simplify-path (path->complete-path app-path) #f)))
(define lib-mp
  (file-path->module-path
   (simplify-path (path->complete-path lib-path) #f)))
(check-equal? (entry-function-label (compilation-entry-function fc))
              (append app-mp '(main)))
(check-true
 (and (member (append lib-mp '(inc))
              (map core-fun-label (core-module-funs
                                   (compilation-core-module fc))))
      #t))
;; Macro-generated require of another file is discovered during expansion and
;; loaded through the same reader/loader callback (not visible to source reader).
(define extra-lib-path (build-path root "extra.rt"))
(define macro-app-path (build-path root "macro-app.rt"))
(write-source extra-lib-path
 "rt
(define-fun (add2 ((s64 x))) s64 (return (+ x 2)))
(provide add2)\n")
(write-source macro-app-path
 "rt
(define-syntax req (syntax-rules () ((_ p) (require p))))
(define-syntax use-lib
  (syntax-rules () ((_ ) (add2 40))))
(req \"extra.rt\")
(define-fun (main ()) s64 (return (use-lib)))
(provide main)\n")
(define mc (compile-rt-file macro-app-path))
(check-true (compilation? mc))
(define extra-lib-mp
  (file-path->module-path
   (simplify-path (path->complete-path extra-lib-path) #f)))
(check-true
 (and (member (append extra-lib-mp '(add2))
              (map core-fun-label
                   (core-module-funs (compilation-core-module mc))))
      #t))
(delete-directory/files root)

;; ---------------------------------------------------------------------------
;; missing explicit runtime export is a require diagnostic

(define bad-src
  #<<EOF
(module app rt
  (require (only-in lib (value missing)))
  (define-fun (main ()) s64 (return 0))
  (provide main))
(module lib rt
  (define-var (s64 x) 1)
  (provide x))
EOF
  )
(check-exn #rx"no such value export: missing"
           (lambda () (compile-rt-source bad-src 'bad.rt)))

;; ---------------------------------------------------------------------------
;; runtime value-only require cycle is caught by module-graph order

(define cycle-src
  #<<EOF
(module a rt
  (require (only-in b (value fb)))
  (define-fun (fa ()) s64 (return fb))
  (provide fa))
(module b rt
  (require (only-in a (value fa)))
  (define-fun (fb ()) s64 (return fa))
  (provide fb))
EOF
  )
(check-exn #rx"module dependency cycle"
           (lambda () (compile-rt-source cycle-src 'cycle.rt)))

(printf "tests/rt/multi-module: ok\n")
