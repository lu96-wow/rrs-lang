#lang racket/base

;; scheme reader vertical slice: independent scheme reader, default syntax
;; module injection, datum normalization, shorthand modules, and diagnostics.

(current-check-handler (lambda (ci) (raise ci)))

(require rackunit
         racket/file
         racket/list
         racket/path
         "../../../rt/compiler/common/api.rkt"
         "../../compiler/reader.rkt")

(define (module-datum mp forms)
  (findf (lambda (f)
           (and (pair? (stx->datum f))
                (eq? (car (stx->datum f)) 'module)
                (equal? (cadr (stx->datum f)) mp)))
         forms))

(define (module-body-datums mp forms)
  (cdddr (stx->datum (module-datum mp forms))))

;; Independent scheme reader rejects rt modules.
(check-exn #rx"scheme reader cannot read module language: rt"
           (lambda ()
             (read-program-string
              "(module app rt (define (main) s64 (return 1)) (provide main))"
              'app)))

;; Default syntax module is always injected into user modules.
(define quoted
  (read-program-string
   "(module m scheme (define x '(1 . 2)) (provide x))"
   'm))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) quoted)
              '(#%scheme-default-syntax m))
(check-equal? (module-body-datums 'm quoted)
              '((require #%scheme-default-syntax)
                (define x (quote (1 . 2)))
                (provide x)))

;; Empty default-module-paths suppresses default injection.
(define no-defaults
  (read-program-string
   "(module m scheme (define x 'a) (provide x))"
   'm #:default-module-paths '()))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) no-defaults) '(m))

;; Shorthand source wraps into a module and injects default syntax.
(define shorthand
  (read-program-string "scheme (define (main) 42)" 'app #:module-path 'app))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) shorthand)
              '(#%scheme-default-syntax app))
(check-equal? (module-body-datums 'app shorthand)
              '((require #%scheme-default-syntax)
                (define (main) 42)))

;; Literal datum normalization covers brackets, braces, chars, bytes, strings.
(define lex-datum
  (stx->datum
   (last (read-program-string
          "(module lex scheme
             ; line comment
             #| outer #| nested |# outer |#
             #;(ignored datum)
             (lists [1 2] {3 . 4} ())
             (quotes 'x `(,y ,@z))
             (chars #\\space #\\newline #\\tab #\\a #\\()
             (bools #t #true #f #false)
             (bytes #u8(0 255) #vu8(1 2))
             (vecs #(1 a) #())
             (syms |a b| ||)
             (str \"a\\n\\t\\r\\a\\b\\v\\f\\0\\\"\\\\\")
             (nums 0 -42 +42 1152921504606846976))"))))
(check-equal?
 lex-datum
 '(module lex scheme
    (require #%scheme-default-syntax)
    (lists (1 2) (3 . 4) ())
    (quotes 'x `(,y ,@z))
    (chars (#%utf8 space) (#%utf8 newline) (#%utf8 tab) (#%utf8 a)
           (#%utf8 |(|))
    (bools #t #t #f #f)
    (bytes (#%bytes 0 255) (#%bytes 1 2))
    (vecs (#%vector 1 a) (#%vector))
    (syms |a b| ||)
    (str (#%string 97 10 9 13 7 8 11 12 0 34 92))
    (nums 0 -42 42 1152921504606846976)))

;; File loading resolves relative require paths and includes defaults.
(define root (make-temporary-file "scheme-reader-~a" 'directory))
(define lib-dir (build-path root "lib"))
(define src-dir (build-path root "src"))
(make-directory* lib-dir)
(make-directory* src-dir)
(define lib-path (build-path lib-dir "util.scm"))
(define app-path (build-path src-dir "app.scm"))
(call-with-output-file lib-path #:exists 'replace
  (lambda (out)
    (display "scheme (define (inc x) (+ x 1)) (provide inc)\n" out)))
(call-with-output-file app-path #:exists 'replace
  (lambda (out)
    (display "scheme (require \"../lib/util.scm\") (define (main) (inc 1)) (provide main)\n" out)))
(define-values (file-modules entry)
  (read-program-file app-path))
(check-equal? (map (lambda (f) (cadr (stx->datum f))) file-modules)
              (list '#%scheme-default-syntax
                    (file-path->module-path lib-path)
                    (file-path->module-path app-path)))
(check-equal? (entry-module-path entry) (file-path->module-path app-path))
(delete-directory/files root)

;; Reader diagnostics for malformed source.
(check-exn #rx"unterminated|unexpected"
           (lambda () (read-program-string "(module m scheme (define x 1)" 'm)))

(printf "tests/reader/reader: ok\n")
